using System.ComponentModel;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace OpenInbox.Windows.Services;

public sealed record GmailInboxChange(string HistoryId, int Count, bool RequiresRefresh = false);

public sealed class GmailAccounts
{
    private const string Scope = "https://www.googleapis.com/auth/gmail.modify";
    private const string ClientIdSuffix = ".apps.googleusercontent.com";
    private static readonly Uri AuthorizationEndpoint = new("https://accounts.google.com/o/oauth2/v2/auth");
    private static readonly Uri TokenEndpoint = new("https://oauth2.googleapis.com/token");
    private static readonly Uri ProfileEndpoint = new("https://gmail.googleapis.com/gmail/v1/users/me/profile");
    private static readonly HttpClient DefaultHttp = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        UseCookies = false
    })
    {
        Timeout = TimeSpan.FromSeconds(30)
    };

    private readonly object sync = new();
    private readonly SemaphoreSlim signIn = new(1);
    private readonly HttpClient http;
    private readonly GmailCredentialStore store;
    private readonly Dictionary<string, AccountSession> sessions = new(StringComparer.OrdinalIgnoreCase);

    public GmailAccounts(string dataDirectory) : this(dataDirectory, DefaultHttp)
    {
    }

    internal GmailAccounts(string dataDirectory, HttpClient http)
    {
        this.http = http;
        store = new GmailCredentialStore(Path.Combine(dataDirectory, "Gmail"));
        try
        {
            if (!Directory.Exists(store.DirectoryPath))
                return;

            foreach (var file in Directory.EnumerateFiles(store.DirectoryPath, "*.account"))
            {
                try
                {
                    var credential = store.Read(file);
                    if (!string.Equals(file, store.PathFor(credential.Email), StringComparison.OrdinalIgnoreCase))
                        throw new InvalidDataException();

                    sessions[credential.Email] = new AccountSession(credential);
                }
                catch (Exception ex) when (IsStorageError(ex))
                {
                    StorageError = "Windows could not unlock a saved Gmail sign-in.";
                }
            }
        }
        catch (Exception ex) when (IsStorageError(ex))
        {
            StorageError = "Windows could not read the saved Gmail sign-ins.";
        }
    }

    public string? StorageError { get; }

    public IReadOnlyList<IMailbox> Mailboxes
    {
        get
        {
            lock (sync)
            {
                return sessions.Values
                    .OrderBy(session => session.Credential.Email, StringComparer.OrdinalIgnoreCase)
                    .Select(session => (IMailbox)new GmailMailbox(this, session.Credential.Email))
                    .ToArray();
            }
        }
    }

    public async Task<IMailbox> ConnectAsync(string jsonPath, CancellationToken ct)
    {
        DesktopClient configuration;
        try
        {
            await using var file = File.OpenRead(jsonPath);
            if (file.Length > 64 * 1024)
                throw new InvalidDataException();

            var client = await JsonSerializer.DeserializeAsync<InstalledClient>(file, cancellationToken: ct);
            configuration = ValidateClient(client?.Installed?.ClientId, client?.Installed?.ClientSecret);
        }
        catch (Exception ex) when (ex is JsonException or IOException or InvalidDataException or UnauthorizedAccessException)
        {
            throw new InvalidOperationException("Choose the JSON file downloaded for a Google Desktop app OAuth client.");
        }

        return await AuthorizeAsync(configuration, null, ct);
    }

    public Task<IMailbox> ConnectAsync(string clientId, string? clientSecret, CancellationToken ct) =>
        AuthorizeAsync(ValidateClient(clientId, clientSecret), null, ct);

    public Task<GmailInboxChange> GetInboxChangesAsync(string accountId, string? historyId, CancellationToken ct) =>
        new GmailMailbox(this, accountId).GetInboxChangesAsync(historyId, ct);

    public Task<IMailbox> ReconnectAsync(string accountId, CancellationToken ct)
    {
        AccountSession session;
        lock (sync)
            session = GetSession(accountId);

        return AuthorizeAsync(
            new DesktopClient(session.Credential.ClientId, session.Credential.ClientSecret), session, ct);
    }

    public void Remove(string accountId)
    {
        lock (sync)
        {
            GetSession(accountId);
            try
            {
                store.Remove(accountId);
            }
            catch (Exception ex) when (IsStorageError(ex))
            {
                throw new InvalidOperationException("Windows could not remove the saved Gmail sign-in.", ex);
            }

            sessions.Remove(accountId);
        }
    }

    internal async Task<string> GetAccessTokenAsync(string accountId, string? rejected, CancellationToken ct)
    {
        AccountSession session;
        lock (sync)
            session = GetSession(accountId);

        await session.RefreshGate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            lock (sync)
            {
                CheckCurrent(session);
                if (session.Token is { } token && token.Value != rejected &&
                    token.ExpiresAt > DateTimeOffset.UtcNow.AddMinutes(1))
                {
                    return token.Value;
                }
            }

            var credential = session.Credential;
            var client = new DesktopClient(credential.ClientId, credential.ClientSecret);
            var result = await RequestTokensAsync(client, new()
            {
                ["grant_type"] = "refresh_token",
                ["refresh_token"] = credential.RefreshToken
            }, ct).ConfigureAwait(false);

            lock (sync)
            {
                CheckCurrent(session);
                if (result.RefreshToken is { Length: > 0 } rotated && rotated != credential.RefreshToken)
                {
                    var replacement = credential with { RefreshToken = rotated };
                    Save(replacement);
                    session.Credential = replacement;
                }

                session.Token = result.Token;
            }

            return result.Token.Value;
        }
        finally
        {
            session.RefreshGate.Release();
        }
    }

    private async Task<IMailbox> AuthorizeAsync(
        DesktopClient configuration, AccountSession? existing, CancellationToken ct)
    {
        if (!await signIn.WaitAsync(0, ct))
            throw new InvalidOperationException("Finish the Gmail sign-in already in progress.");

        try
        {
            var state = GmailEncoding.Base64Url(RandomNumberGenerator.GetBytes(32));
            var verifier = GmailEncoding.Base64Url(RandomNumberGenerator.GetBytes(32));
            var challenge = GmailEncoding.Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));

            var (code, redirectUri) = await GoogleLoopback.ReceiveAsync(redirect =>
            {
                var query = new Dictionary<string, string>
                {
                    ["client_id"] = configuration.ClientId,
                    ["redirect_uri"] = redirect,
                    ["response_type"] = "code",
                    ["scope"] = Scope,
                    ["state"] = state,
                    ["code_challenge"] = challenge,
                    ["code_challenge_method"] = "S256",
                    ["access_type"] = "offline",
                    ["prompt"] = "consent select_account"
                };
                if (existing is not null)
                    query["login_hint"] = existing.Credential.Email;

                return new UriBuilder(AuthorizationEndpoint) { Query = GmailEncoding.Query(query) }.Uri;
            }, state, ct).ConfigureAwait(false);

            var result = await RequestTokensAsync(configuration, new()
            {
                ["grant_type"] = "authorization_code",
                ["code"] = code,
                ["redirect_uri"] = redirectUri,
                ["code_verifier"] = verifier
            }, ct).ConfigureAwait(false);
            var email = await GetEmailAsync(result.Token.Value, ct).ConfigureAwait(false);

            lock (sync)
            {
                ct.ThrowIfCancellationRequested();
                if (existing is not null)
                {
                    CheckCurrent(existing);
                    if (!string.Equals(email, existing.Credential.Email, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException($"Choose {existing.Credential.Email} when reconnecting this Gmail account.");
                }

                sessions.TryGetValue(email, out var previous);
                var refreshToken = result.RefreshToken;
                if (string.IsNullOrWhiteSpace(refreshToken) &&
                    previous?.Credential.ClientId == configuration.ClientId)
                {
                    refreshToken = previous.Credential.RefreshToken;
                }

                if (string.IsNullOrWhiteSpace(refreshToken))
                    throw new InvalidOperationException("Google did not return a refresh token. Connect the account again and grant Gmail access.");

                var credential = new GmailCredential(email, configuration.ClientId, configuration.ClientSecret, refreshToken);
                Save(credential);
                sessions[email] = new AccountSession(credential) { Token = result.Token };
            }

            return new GmailMailbox(this, email);
        }
        finally
        {
            signIn.Release();
        }
    }

    private async Task<TokenResult> RequestTokensAsync(
        DesktopClient configuration, Dictionary<string, string> values, CancellationToken ct)
    {
        values["client_id"] = configuration.ClientId;
        if (!string.IsNullOrEmpty(configuration.ClientSecret))
            values["client_secret"] = configuration.ClientSecret;

        using var content = new FormUrlEncodedContent(values);
        using var request = new HttpRequestMessage(HttpMethod.Post, TokenEndpoint) { Content = content };
        using var response = await SendAsync(request, ct).ConfigureAwait(false);
        using var data = await ReadJsonAsync(response, ct).ConfigureAwait(false);
        var root = data.RootElement;

        if (!response.IsSuccessStatusCode)
        {
            var message = GmailEncoding.Value(root, "error") switch
            {
                "invalid_grant" => "Your Google sign-in expired or was revoked. Reconnect the Gmail account.",
                "invalid_client" => "Google rejected the Desktop app OAuth client. Check the client ID and secret.",
                "access_denied" => "Google denied Gmail access. Check the consent screen and your test users.",
                _ => $"Google could not complete sign-in (HTTP {(int)response.StatusCode})."
            };
            throw new InvalidOperationException(message);
        }

        var accessToken = GmailEncoding.Value(root, "access_token");
        var expiration = GmailEncoding.Int64(root, "expires_in");
        if (string.IsNullOrWhiteSpace(accessToken) || expiration is not (> 0 and <= int.MaxValue))
        {
            throw new InvalidOperationException("Google returned an incomplete sign-in response.");
        }

        var scope = GmailEncoding.Value(root, "scope");
        if (scope is not null && !scope.Split(' ', StringSplitOptions.RemoveEmptyEntries).Contains(Scope))
            throw new InvalidOperationException("Gmail access was not granted. Reconnect the account and grant Gmail access.");

        return new TokenResult(
            new AccessToken(accessToken, DateTimeOffset.UtcNow.AddSeconds(expiration.Value)),
            GmailEncoding.Value(root, "refresh_token"));
    }

    private async Task<string> GetEmailAsync(string token, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, ProfileEndpoint);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        using var response = await SendAsync(request, ct).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
            throw new InvalidOperationException("Google could not read the Gmail profile. Check that the Gmail API is enabled and access was granted.");

        using var data = await ReadJsonAsync(response, ct).ConfigureAwait(false);
        var email = GmailEncoding.Value(data.RootElement, "emailAddress");
        if (string.IsNullOrWhiteSpace(email) || !email.Contains('@'))
            throw new InvalidOperationException("Google did not return a Gmail address.");

        return email;
    }

    internal async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        try
        {
            return await http.SendAsync(request, ct).ConfigureAwait(false);
        }
        catch (HttpRequestException ex)
        {
            throw new InvalidOperationException("Could not reach Google. Check your connection and try again.", ex);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new InvalidOperationException("Google took too long to respond. Try again.");
        }
    }

    internal static async Task<JsonDocument> ReadJsonAsync(HttpResponseMessage response, CancellationToken ct)
    {
        try
        {
            await using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
            var document = await JsonDocument.ParseAsync(stream, cancellationToken: ct).ConfigureAwait(false);
            if (document.RootElement.ValueKind == JsonValueKind.Object)
                return document;

            document.Dispose();
            throw new JsonException();
        }
        catch (JsonException)
        {
            throw new InvalidOperationException("Google returned a response Open Inbox could not read.");
        }
    }

    private void Save(GmailCredential credential)
    {
        try
        {
            store.Save(credential);
        }
        catch (Exception ex) when (IsStorageError(ex))
        {
            throw new InvalidOperationException("Windows could not protect and save the Gmail sign-in.", ex);
        }
    }

    private AccountSession GetSession(string accountId) =>
        sessions.TryGetValue(accountId, out var session)
            ? session
            : throw new InvalidOperationException("This Gmail account is no longer connected.");

    private void CheckCurrent(AccountSession expected)
    {
        if (!ReferenceEquals(GetSession(expected.Credential.Email), expected))
            throw new InvalidOperationException("This Gmail sign-in changed. Try again.");
    }

    private static DesktopClient ValidateClient(string? clientId, string? clientSecret)
    {
        clientId = clientId?.Trim();
        clientSecret = string.IsNullOrWhiteSpace(clientSecret) ? null : clientSecret.Trim();

        if (clientId is null || clientId.Length <= ClientIdSuffix.Length || clientId.Length > 256 ||
            !clientId.EndsWith(ClientIdSuffix, StringComparison.Ordinal) ||
            clientId.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('-' or '_' or '.')) ||
            clientSecret is not null && (clientSecret.Length > 1024 || clientSecret.Any(char.IsWhiteSpace)))
        {
            throw new InvalidOperationException("Enter a valid Google Desktop app OAuth client ID and secret.");
        }

        return new DesktopClient(clientId, clientSecret);
    }

    private static bool IsStorageError(Exception ex) =>
        ex is IOException or InvalidDataException or UnauthorizedAccessException or JsonException or CryptographicException or Win32Exception;

    private sealed class AccountSession(GmailCredential credential)
    {
        public GmailCredential Credential { get; set; } = credential;
        public AccessToken? Token { get; set; }
        public SemaphoreSlim RefreshGate { get; } = new(1);
    }

    private sealed record DesktopClient(
        [property: JsonPropertyName("client_id")] string ClientId,
        [property: JsonPropertyName("client_secret")] string? ClientSecret);

    private sealed record InstalledClient([property: JsonPropertyName("installed")] DesktopClient? Installed);
    private sealed record AccessToken(string Value, DateTimeOffset ExpiresAt);
    private sealed record TokenResult(AccessToken Token, string? RefreshToken);
}

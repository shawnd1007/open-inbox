using System.ComponentModel;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace OpenInbox.Windows.Services;

internal static class GoogleLoopback
{
    public static async Task<(string Code, string RedirectUri)> ReceiveAsync(
        Func<string, Uri> makeAuthorizationUri, string state, CancellationToken ct)
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0) { ExclusiveAddressUse = true };
        try
        {
            listener.Start();
        }
        catch (SocketException ex)
        {
            throw new InvalidOperationException("Windows could not open the local Google sign-in callback.", ex);
        }

        var redirect = $"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}/";
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromMinutes(3));

        ct.ThrowIfCancellationRequested();
        try
        {
            using var browser = Process.Start(new ProcessStartInfo(makeAuthorizationUri(redirect).AbsoluteUri)
            {
                UseShellExecute = true
            });
        }
        catch (Win32Exception ex)
        {
            throw new InvalidOperationException("Windows could not open the browser for Google sign-in.", ex);
        }

        try
        {
            while (true)
            {
                using var client = await listener.AcceptTcpClientAsync(timeout.Token).ConfigureAwait(false);
                await using var stream = client.GetStream();
                using var requestTimeout = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token);
                requestTimeout.CancelAfter(TimeSpan.FromSeconds(3));

                Dictionary<string, string>? query;
                try
                {
                    query = await ReadRequestAsync(stream, requestTimeout.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (!timeout.IsCancellationRequested)
                {
                    continue;
                }
                catch (IOException)
                {
                    continue;
                }

                if (query is null || !query.TryGetValue("state", out var receivedState) ||
                    !CryptographicOperations.FixedTimeEquals(
                        Encoding.UTF8.GetBytes(receivedState), Encoding.ASCII.GetBytes(state)))
                {
                    await ReplyAsync(stream, false, "This request did not match the sign-in in progress.", requestTimeout.Token)
                        .ConfigureAwait(false);
                    continue;
                }

                if (query.TryGetValue("error", out _))
                {
                    await ReplyAsync(stream, false, "Google sign-in was not completed. Return to Open Inbox.", requestTimeout.Token)
                        .ConfigureAwait(false);
                    throw new InvalidOperationException("Google authorization was canceled or denied.");
                }

                if (!query.TryGetValue("code", out var code) || string.IsNullOrWhiteSpace(code))
                {
                    await ReplyAsync(stream, false, "This response did not include an authorization code.", requestTimeout.Token)
                        .ConfigureAwait(false);
                    continue;
                }

                await ReplyAsync(stream, true, "Google returned to Open Inbox. You can close this tab.", requestTimeout.Token)
                    .ConfigureAwait(false);
                return (code, redirect);
            }
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new InvalidOperationException("Google sign-in timed out. Try connecting again.");
        }
    }

    private static async Task<Dictionary<string, string>?> ReadRequestAsync(NetworkStream stream, CancellationToken ct)
    {
        var buffer = new byte[8192];
        var count = 0;
        while (count < buffer.Length)
        {
            var read = await stream.ReadAsync(buffer.AsMemory(count), ct).ConfigureAwait(false);
            if (read == 0)
                return null;
            count += read;

            var request = Encoding.ASCII.GetString(buffer, 0, count);
            var lineEnd = request.IndexOf("\r\n", StringComparison.Ordinal);
            if (lineEnd < 0 || !request.Contains("\r\n\r\n", StringComparison.Ordinal))
                continue;

            var line = request[..lineEnd].Split(' ');
            if (line.Length != 3 || line[0] != "GET" || !line[1].StartsWith("/?", StringComparison.Ordinal))
                return null;

            var query = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var pair in line[1][2..].Split('&'))
            {
                var separator = pair.IndexOf('=');
                if (separator < 1)
                    continue;

                var key = WebUtility.UrlDecode(pair[..separator]);
                if (!query.TryAdd(key, WebUtility.UrlDecode(pair[(separator + 1)..])))
                    return null;
            }

            return query;
        }

        return null;
    }

    private static async Task ReplyAsync(NetworkStream stream, bool success, string text, CancellationToken ct)
    {
        var status = success ? "200 OK" : "400 Bad Request";
        var body = Encoding.UTF8.GetBytes(text);
        var headers = Encoding.ASCII.GetBytes(
            $"HTTP/1.1 {status}\r\nContent-Type: text/plain; charset=utf-8\r\n" +
            $"Content-Length: {body.Length}\r\nCache-Control: no-store\r\n" +
            "Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n");
        try
        {
            await stream.WriteAsync(headers, ct).ConfigureAwait(false);
            await stream.WriteAsync(body, ct).ConfigureAwait(false);
        }
        catch (IOException)
        {
            // The browser can close the callback tab before the return message arrives.
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            // The callback has already been read. The return message is optional.
        }
    }
}

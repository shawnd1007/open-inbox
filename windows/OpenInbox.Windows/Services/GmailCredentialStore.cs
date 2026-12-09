using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace OpenInbox.Windows.Services;

internal sealed record GmailCredential(string Email, string ClientId, string? ClientSecret, string RefreshToken);

internal sealed class GmailCredentialStore(string directoryPath)
{
    public string DirectoryPath { get; } = Path.GetFullPath(directoryPath);

    public string PathFor(string email)
    {
        var key = SHA256.HashData(Encoding.UTF8.GetBytes(email.ToLowerInvariant()));
        return Path.Combine(DirectoryPath, Convert.ToHexString(key) + ".account");
    }

    public GmailCredential Read(string path)
    {
        using var stream = File.OpenRead(path);
        if (stream.Length is < 1 or > 64 * 1024)
            throw new InvalidDataException();

        var encrypted = new byte[stream.Length];
        stream.ReadExactly(encrypted);
        var json = WindowsDataProtection.Unprotect(encrypted);
        try
        {
            var account = JsonSerializer.Deserialize<GmailCredential>(json);
            if (account is null || string.IsNullOrWhiteSpace(account.Email) || !account.Email.Contains('@') ||
                string.IsNullOrWhiteSpace(account.ClientId) || string.IsNullOrWhiteSpace(account.RefreshToken))
            {
                throw new InvalidDataException();
            }

            return account;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(json);
        }
    }

    public void Save(GmailCredential credential)
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(credential);
        byte[] encrypted;
        try
        {
            encrypted = WindowsDataProtection.Protect(json);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(json);
        }

        Directory.CreateDirectory(DirectoryPath);
        var destination = PathFor(credential.Email);
        var temporary = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write))
            {
                stream.Write(encrypted);
                stream.Flush(flushToDisk: true);
            }

            File.Move(temporary, destination, overwrite: true);
        }
        finally
        {
            File.Delete(temporary);
        }
    }

    public void Remove(string email) => File.Delete(PathFor(email));
}

internal static class WindowsDataProtection
{
    // With no machine flag, Windows scopes the encrypted bytes to the signed-in user.
    private const int NoUi = 1;

    public static byte[] Protect(byte[] data) => Transform(data, protect: true);
    public static byte[] Unprotect(byte[] data) => Transform(data, protect: false);

    private static byte[] Transform(byte[] data, bool protect)
    {
        var memory = GCHandle.Alloc(data, GCHandleType.Pinned);
        var input = new DataBlob(data.Length, memory.AddrOfPinnedObject());
        DataBlob output = default;
        try
        {
            var success = protect
                ? CryptProtectData(ref input, null, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, NoUi, out output)
                : CryptUnprotectData(ref input, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, NoUi, out output);

            if (!success)
                throw new Win32Exception(Marshal.GetLastWin32Error());

            var result = new byte[output.Length];
            Marshal.Copy(output.Bytes, result, 0, result.Length);
            return result;
        }
        finally
        {
            if (output.Bytes != IntPtr.Zero)
            {
                if (!protect && output.Length > 0)
                    Marshal.Copy(new byte[output.Length], 0, output.Bytes, output.Length);

                LocalFree(output.Bytes);
            }

            memory.Free();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob(int length, IntPtr bytes)
    {
        public int Length = length;
        public IntPtr Bytes = bytes;
    }

    [DllImport("crypt32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(
        ref DataBlob input, string? description, IntPtr entropy, IntPtr reserved, IntPtr prompt,
        int flags, out DataBlob output);

    [DllImport("crypt32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(
        ref DataBlob input, IntPtr description, IntPtr entropy, IntPtr reserved, IntPtr prompt,
        int flags, out DataBlob output);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
}

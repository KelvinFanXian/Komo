using System.Buffers.Binary;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Text.Json.Serialization;

// Desktop-only preview. No login fields, SQL, database driver session or stored credentials.
[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
sealed record PreviewEndpoint(string host, int port);

static class CertificatePreview
{
    public static async Task Run(string input, CancellationToken stop)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop);
        deadline.CancelAfter(TimeSpan.FromSeconds(7));
        try
        {
            var endpoint = JsonSerializer.Deserialize<PreviewEndpoint>(input);
            if (endpoint == null || string.IsNullOrEmpty(endpoint.host) || endpoint.host.Length > 255 ||
                endpoint.port is < 1 or > 65535 || Uri.CheckHostName(endpoint.host) == UriHostNameType.Unknown)
                throw new Rejected("incomplete_target");
            byte[] der = await Fetch(endpoint, deadline.Token);
            ServerTls.Validate(der, DateTime.UtcNow);
            deadline.Token.ThrowIfCancellationRequested();
            Console.WriteLine(JsonSerializer.Serialize(new { decision = "preview", certificate = der }));
        }
        catch (Exception e)
        {
            string decision = stop.IsCancellationRequested ? "query_cancelled" :
                deadline.IsCancellationRequested ? "connection_timeout" : e switch {
                    Rejected r => r.Code,
                    JsonException => "invalid_request",
                    InvalidDataException or EndOfStreamException => "tls_handshake_failed",
                    _ => ServerTls.Classify(e, false)
                };
            Console.WriteLine(JsonSerializer.Serialize(new { decision }));
        }
    }

    static async Task<byte[]> Fetch(PreviewEndpoint endpoint, CancellationToken ct)
    {
        using var client = new TcpClient();
        await client.ConnectAsync(endpoint.host, endpoint.port, ct);
        using var frames = new PreloginStream(client.GetStream());
        await frames.Negotiate(ct);
        using var tls = new SslStream(frames);
        byte[]? presented = null;
        var options = new SslClientAuthenticationOptions {
            TargetHost = endpoint.host,
            AllowTlsResume = false,
            CertificateChainPolicy = new X509ChainPolicy {
                RevocationMode = X509RevocationMode.NoCheck, DisableCertificateDownloads = true
            },
            RemoteCertificateValidationCallback = (_, cert, _, _) => {
                presented = cert?.GetRawCertData();
                // Preview deliberately rejects the handshake. Only a later, separately
                // authorized SqlClient read can authenticate with a user-confirmed pin.
                return false;
            }
        };
        try { await tls.AuthenticateAsClientAsync(options, ct); }
        catch (AuthenticationException) when (presented != null) { return presented; }
        throw new Rejected("tls_handshake_failed");
    }
}

// MS-TDS 2.2.6.5: SQL Server 7.x protocol wraps TLS records in PRELOGIN packets.
// This stream is intentionally limited to the handshake, with no LOGIN7 implementation.
sealed class PreloginStream(NetworkStream wire) : Stream
{
    const int Header = 8;
    int remaining;
    int budget = 256 * 1024;

    public async Task Negotiate(CancellationToken ct)
    {
        // VERSION (6 bytes), ENCRYPTION (1 byte, ENCRYPT_ON), option terminator and values.
        await WriteAsync(Convert.FromHexString("00000B00060100110001FF10000000000001"), ct);
        using var reply = new MemoryStream();
        bool last;
        do
        {
            (int count, bool end) = await HeaderAsync(ct);
            if (reply.Length + count > 4096) throw new InvalidDataException();
            var bytes = new byte[count];
            await wire.ReadExactlyAsync(bytes, ct);
            reply.Write(bytes);
            last = end;
        } while (!last);
        VerifyEncryption(reply.ToArray());
    }

    internal static void VerifyEncryption(ReadOnlySpan<byte> reply)
    {
        int encryption = -1;
        for (int i = 0; i < reply.Length; i += 5)
        {
            if (reply[i] == 0xff)
            {
                if (encryption > i && reply[encryption] is 1 or 3) return;
                throw new Rejected("tls_not_supported");
            }
            if (i + 5 > reply.Length || (i == 0 && reply[i] != 0)) throw new InvalidDataException();
            int offset = BinaryPrimitives.ReadUInt16BigEndian(reply[(i + 1)..]);
            int length = BinaryPrimitives.ReadUInt16BigEndian(reply[(i + 3)..]);
            if (offset + length > reply.Length) throw new InvalidDataException();
            if (reply[i] == 1)
            {
                if (length != 1 || encryption != -1) throw new InvalidDataException();
                encryption = offset;
            }
        }
        throw new InvalidDataException();
    }

    async ValueTask<(int, bool)> HeaderAsync(CancellationToken ct)
    {
        byte[] header = new byte[Header];
        await wire.ReadExactlyAsync(header, ct);
        int size = BinaryPrimitives.ReadUInt16BigEndian(header.AsSpan(2));
        // Older SQL Server versions return 0x04; newer versions also use 0x12.
        if (header[0] is not (4 or 18) || size <= Header || size > budget) throw new InvalidDataException();
        budget -= size;
        return (size - Header, (header[1] & 1) != 0);
    }

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
    {
        if (buffer.IsEmpty) return 0;
        if (remaining == 0) (remaining, _) = await HeaderAsync(ct);
        int read = await wire.ReadAsync(buffer[..Math.Min(remaining, buffer.Length)], ct);
        if (read == 0) throw new EndOfStreamException();
        remaining -= read;
        return read;
    }

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken ct = default)
    {
        byte id = 1;
        while (!buffer.IsEmpty)
        {
            int count = Math.Min(buffer.Length, 4096 - Header);
            var packet = new byte[Header + count];
            packet[0] = 18;
            packet[1] = (byte)(count == buffer.Length ? 1 : 0);
            BinaryPrimitives.WriteUInt16BigEndian(packet.AsSpan(2), (ushort)packet.Length);
            packet[6] = id++;
            buffer[..count].CopyTo(packet.AsMemory(Header));
            await wire.WriteAsync(packet, ct);
            buffer = buffer[count..];
        }
    }

    public override bool CanRead => true;
    public override bool CanWrite => true;
    public override bool CanSeek => false;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
}

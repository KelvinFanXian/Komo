using Microsoft.Data.SqlClient;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

static class ServerTls
{
    // SqlClient takes a file path. Materialize only the verified public DER for OpenAsync.
    internal static async Task<SqlConnection> Open(Target target, CancellationToken ct)
    {
        var options = new SqlConnectionStringBuilder {
            DataSource = $"tcp:{target.host},{target.port}", InitialCatalog = target.database,
            UserID = target.account, Password = target.password, ApplicationName = "Komo",
            Encrypt = SqlConnectionEncryptOption.Mandatory, TrustServerCertificate = false,
            ConnectTimeout = 5, ConnectRetryCount = 0, Pooling = false, PersistSecurityInfo = false
        };
        DirectoryInfo? directory = null;
        SqlConnection? db = null;
        try
        {
            if (target.certificate is { } der)
            {
                Validate(der, DateTime.UtcNow);
                try
                {
                    directory = Directory.CreateTempSubdirectory("komo-tls-");
                    string path = Path.Combine(directory.FullName, "server.cer");
                    using (var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                        stream.Write(der);
                    options.ServerCertificate = path;
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                {
                    throw new Rejected("certificate_unavailable");
                }
            }
            db = new SqlConnection(options.ConnectionString);
            await db.OpenAsync(ct);
            return db;
        }
        catch (Exception e)
        {
            db?.Dispose();
            if (e is Rejected or OperationCanceledException || ct.IsCancellationRequested) throw;
            throw new Rejected(Classify(e, target.certificate != null));
        }
        finally
        {
            if (directory != null)
            {
                try { directory.Delete(recursive: true); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
            }
        }
    }

    internal static void Validate(byte[] der, DateTime now)
    {
        if (der.Length is 0 or > 32768) throw new Rejected("certificate_invalid");
        try
        {
            using var cert = X509CertificateLoader.LoadCertificate(der);
            if (!cert.RawData.AsSpan().SequenceEqual(der)) throw new Rejected("certificate_invalid");
            if (cert.NotBefore.ToUniversalTime() > now) throw new Rejected("certificate_not_yet_valid");
            if (cert.NotAfter.ToUniversalTime() <= now) throw new Rejected("certificate_expired");
        }
        catch (CryptographicException) { throw new Rejected("certificate_invalid"); }
    }

    // Provider detail is used only for local classification. Never return exception text.
    internal static string Classify(Exception error, bool pinned)
    {
        if (error is SqlException sql)
        {
            switch (sql.Number)
            {
                case -2: return "connection_timeout";
                case 18452 or 18456 or 18487 or 18488: return "authentication_failed";
                case 4060: return "database_denied";
            }
        }

        bool tls = false;
        for (Exception? e = error; e != null; e = e.InnerException)
        {
            if (e is SocketException socket)
                return socket.SocketErrorCode switch {
                    SocketError.HostNotFound or SocketError.TryAgain or SocketError.NoData => "dns_failed",
                    SocketError.ConnectionRefused => "connection_refused",
                    SocketError.TimedOut => "connection_timeout",
                    _ => "network_failed"
                };
            if (e is TimeoutException) return "connection_timeout";
            bool Has(string text) => e.Message.Contains(text, StringComparison.OrdinalIgnoreCase);
            if (Has("certificate") || Has("UntrustedRoot") || Has("PartialChain"))
            {
                if (pinned) return "certificate_mismatch";
                if (Has("RemoteCertificateNameMismatch") || Has("name mismatch")) return "certificate_name_mismatch";
                if (Has("UntrustedRoot") || Has("PartialChain") || Has("not trusted")) return "certificate_untrusted";
                return "certificate_invalid";
            }
            tls |= e is AuthenticationException || Has("SSL Provider") || Has("TLS handshake");
        }
        return tls ? "tls_handshake_failed" : "connection_failed";
    }
}

using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Data.SqlClient;

CultureInfo.DefaultThreadCurrentCulture = CultureInfo.InvariantCulture;
using var stop = new CancellationTokenSource();
using var signal = PosixSignalRegistration.Create(PosixSignal.SIGTERM, ctx => {
    ctx.Cancel = true;
    stop.Cancel();
});
if (args is ["--certificate-preview"])
{
    await CertificatePreview.Run(Console.ReadLine() ?? "", stop.Token);
    return;
}
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(18));
using var both = CancellationTokenSource.CreateLinkedTokenSource(stop.Token, timeout.Token);
try
{
    var query = JsonSerializer.Deserialize<Query>(Console.ReadLine()!)!;
    var policy = QueryPolicy.Parse(query.sql);
    var parameters = Binding.Validate(policy, query.parameters);
    Console.WriteLine(query.pinned ? "connectPinned" : "connect");
    var target = JsonSerializer.Deserialize<Target>(Console.ReadLine()!)!;
    var page = await Session.Run(query, policy, parameters, target, both.Token);
    both.Token.ThrowIfCancellationRequested();
    Console.WriteLine(JsonSerializer.Serialize(page));
}
catch (Exception e)
{
    var code = stop.IsCancellationRequested ? "query_cancelled" : timeout.IsCancellationRequested ? "query_timeout"
        : e switch {
            Rejected error => error.Code,
            OperationCanceledException => "query_cancelled",
            SqlException sql => sql.Number switch {
                1222 => "lock_timeout", -2 => "query_timeout", 1205 => "deadlock",
                229 or 230 or 297 or 916 => "read_scope_denied",
                207 or 208 => "object_unavailable",
                _ when sql.Class >= 20 || sql.Number is 0 or 64 or 233 or 10054 => "connection_lost",
                _ => "query_failed"
            },
            _ => "query_failed"
        };
    Console.WriteLine(JsonSerializer.Serialize(new {decision = code}));
}

using System.Data.SqlTypes;
using System.Globalization;
using System.Text.Json;

CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
void Assert(bool ok, string message)
{
    if (!ok) throw new Exception(message);
}
void Reject(Action run, params string[] codes)
{
    try { run(); }
    catch (Rejected e) when (codes.Contains(e.Code)) { return; }
    throw new Exception("Expected rejection");
}

foreach (var sql in new[] {
    "SELECT TABLE_NAME,COLUMN_NAME,DATA_TYPE,NUMERIC_SCALE FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_SCHEMA='dbo' AND TABLE_NAME IN ('a','b') ORDER BY TABLE_NAME,ORDINAL_POSITION",
    "SELECT k.COLUMN_NAME,k.ORDINAL_POSITION FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE k INNER JOIN INFORMATION_SCHEMA.TABLE_CONSTRAINTS t ON k.CONSTRAINT_NAME=t.CONSTRAINT_NAME WHERE t.CONSTRAINT_TYPE IN ('PRIMARY KEY','UNIQUE')",
    "SELECT TOP (20) [f4] AS product_code, COUNT_BIG(*) AS bill_count FROM [dbo].[sample] WHERE [f4] IS NOT NULL GROUP BY [f4] HAVING COUNT_BIG(*) > 1 ORDER BY bill_count DESC,[f4];",
    "WITH c AS (SELECT h.id,SUM(d.qty) AS qty FROM dbo.head h LEFT JOIN dbo.detail d ON d.parent=h.id GROUP BY h.id) SELECT id,ROW_NUMBER() OVER(ORDER BY id) AS rn FROM c UNION ALL SELECT id,0 FROM dbo.archive",
    "SELECT CASE WHEN EXISTS(SELECT 1 FROM dbo.items d WHERE d.id=h.id) THEN N'在' ELSE NULL END AS 状态 FROM dbo.head h WHERE h.id IN (SELECT id FROM dbo.items)",
    "SELECT CAST(id AS bigint),CONVERT(nvarchar(12),id),COALESCE(LTRIM(RTRIM(code)),N''),ISNULL(LEN(code),0),DATALENGTH(code) FROM dbo.items WHERE code LIKE N'中%'",
    "SELECT COUNT(DISTINCT code),MIN(dt),MAX(dt) FROM dbo.items WHERE dt<DATEADD(day,1,@until)"
}) QueryPolicy.Parse(sql);

foreach (var sql in new[] {
    "SELECT * FROM dbo.items", "SELECT a.* FROM dbo.items a", "SELECT id INTO dbo.copy FROM dbo.items",
    "SELECT 1; SELECT 2", "SELECT 1\nGO", "USE other", "EXEC sp_help", "DROP TABLE dbo.t",
    "UPDATE dbo.t SET id=2", "WITH c AS (SELECT id FROM dbo.t) DELETE FROM c",
    "WITH c AS (SELECT id FROM c) SELECT id FROM c", "SELECT NEXT VALUE FOR dbo.seq",
    "SELECT id FROM db.dbo.t", "SELECT id FROM srv.db.dbo.t", "SELECT id FROM dbo.t WITH (UPDLOCK)",
    "SELECT id FROM dbo.t (NOLOCK)", "SELECT id FROM OPENQUERY(s,'SELECT 1')",
    "SELECT @@VERSION", "SELECT dbo.fn(id) FROM dbo.t", "SELECT id FROM sys.objects",
    "SELECT id FROM dbo.t WHERE EXISTS(SELECT 1 FROM db.dbo.t)",
    "SELECT id FROM dbo.t WHERE [pass_word]='x'", "SELECT id FROM dbo.t ORDER BY mobile",
    "SELECT MAX(token) AS x FROM dbo.t", "SELECT id FROM dbo.t OPTION(RECOMPILE)",
    "SET ROWCOUNT 1", "BEGIN TRANSACTION", "SELECT 1 /* text */", "SELECT @id=1"
}) Reject(() => QueryPolicy.Parse(sql), "unsupported_statement", "read_scope_denied");

var plan = QueryPolicy.Parse("SELECT id FROM dbo.t WHERE id>@after AND dt<DATEADD(day,1,@end) ORDER BY id");
Assert(plan.Columns.SetEquals(["id","dt"]), "source columns");
Binding[] args1 = [new("after","bigint","9223372036854775807"),new("end","datetime2","2026-01-01T12:00:00.1234567")];
var bound = Binding.Validate(plan, args1);
Assert((long)bound[0].Value == long.MaxValue && Page.FormatTime((DateTime)bound[1].Value,7) == args1[1].value, "bind");
Reject(() => Binding.Validate(plan,[args1[0]]), "invalid_parameters");
Reject(() => Binding.Validate(plan,[..args1,args1[0]]), "invalid_parameters");
Reject(() => Binding.Validate(plan,[new("after","int","1; DELETE"),args1[1]]), "invalid_parameters");
const string amount = "123456789012345678901234567890.12345678";
var number = Binding.Validate(QueryPolicy.Parse("SELECT @value"), [new("value","decimal",amount)]);
Assert(((SqlDecimal)number[0].Value).ToString()==amount, "decimal precision");

var cells = new string?[] {null, "", " ", "00017", "中\t文\n ", amount, long.MaxValue.ToString()};
var roundtrip = Page.Collect(["a","b","c","d","e","f","g"], Enumerable.Repeat("nvarchar",7).ToArray(), [cells]);
var result = JsonDocument.Parse(JsonSerializer.Serialize(roundtrip)).RootElement;
Assert(result.GetProperty("rows")[0].EnumerateArray().Select(c=>c.GetString()).SequenceEqual(cells),"text fidelity");
foreach (var count in new[]{0,99,100,101,250,120001})
{
    var seen = new HashSet<int>();
    var last = 0;
    int pages = 0;
    while (true)
    {
        var page = Page.Collect(["dt","id"], ["datetime2","bigint"],
            Enumerable.Range(last+1,count-last).Select(id=>new[]{"2026-01-01T00:00:00.0000001",id.ToString()}));
        pages++;
        foreach (var row in page.rows) { last = int.Parse(row[1]!); Assert(seen.Add(last), "duplicate"); }
        if (!page.truncated) break;
        Assert(page.rows.Count==100 && page.truncationReason=="rows", "row limit");
    }
    Assert(seen.Count == count && pages == Math.Max(1,(count+99)/100), "pagination");
}
var wide = Enumerable.Repeat(new[]{new string('x',4000)},10).ToArray();
var first = Page.Collect(["x"],["nvarchar"],wide);
var next = Page.Collect(["x"],["nvarchar"],wide.Skip(first.returnedRows));
Assert(first.truncationReason=="bytes" && first.returnedRows+next.returnedRows==10, "byte cap");
Reject(()=>Page.Collect(["x"],["nvarchar"],[[new string('x',4097)]]),"cell_too_large");
Reject(()=>Page.Collect(["x","y"],["nvarchar","nvarchar"],[[new string('中',4000),new string('中',4000)]]),"row_too_large");
Reject(() => ServerTls.Validate([0x30,0], DateTime.UtcNow), "certificate_invalid");
Assert(ServerTls.Classify(new Exception("RemoteCertificateNameMismatch"), false) == "certificate_name_mismatch", "name");
Assert(ServerTls.Classify(new Exception("certificate"), true) == "certificate_mismatch", "pin");
Assert(ServerTls.Classify(new Exception("UntrustedRoot"), false) == "certificate_untrusted", "trust");
Assert(ServerTls.Classify(new System.Security.Authentication.AuthenticationException("handshake"), false)
    == "tls_handshake_failed", "TLS");
Assert(ServerTls.Classify(new Exception("private details"), false) == "connection_failed", "unknown");
Assert(ServerTls.Classify(new TimeoutException(), true) == "connection_timeout", "timeout");
foreach (var (socket, code) in new[] {
    (System.Net.Sockets.SocketError.HostNotFound, "dns_failed"),
    (System.Net.Sockets.SocketError.ConnectionRefused, "connection_refused"),
    (System.Net.Sockets.SocketError.NetworkUnreachable, "network_failed")
}) Assert(ServerTls.Classify(new Exception("wrapper", new System.Net.Sockets.SocketException((int)socket)), false)
         == code, "network");
var prelogin = Convert.FromHexString("00000B00060100110001FF10000000000001");
PreloginStream.VerifyEncryption(prelogin);
prelogin[^1] = 3;
PreloginStream.VerifyEncryption(prelogin);
foreach (var mode in new byte[] {0, 2, 255})
{
    prelogin[^1] = mode;
    Reject(() => PreloginStream.VerifyEncryption(prelogin), "tls_not_supported");
}
foreach (var malformed in new[] { "", "0000", "00000B000601FFFF0001FF", "00000B00060100110002FF" })
{
    try { PreloginStream.VerifyEncryption(Convert.FromHexString(malformed)); }
    catch (InvalidDataException) { continue; }
    throw new Exception("Invalid PRELOGIN accepted");
}
Console.WriteLine("SQL Server offline checks passed");

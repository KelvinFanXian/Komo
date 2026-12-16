using Microsoft.Data.SqlClient;
using System.Data;

record Target(string host, int port, string database, string account, string password);
record Query(string sql, Binding[] parameters);

sealed class Session
{
    // Inspect effective permissions (including role and column grants), not just role names.
    const string Verify = """
        SET LOCK_TIMEOUT 2000;
        SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
        SET QUOTED_IDENTIFIER ON;
        SELECT DB_NAME(), ORIGINAL_LOGIN(), SUSER_SNAME(),
            CASE WHEN EXISTS (SELECT 1 FROM sys.fn_my_permissions(NULL,'DATABASE')
                WHERE permission_name IN ('UPDATE','INSERT','DELETE','EXECUTE','CONTROL','ALTER',
                    'ALTER ANY SCHEMA','IMPERSONATE ANY USER','CREATE TABLE','CREATE PROCEDURE'))
              OR EXISTS (SELECT 1 FROM sys.fn_my_permissions(NULL,'SERVER')
                WHERE permission_name IN ('CONTROL SERVER','IMPERSONATE ANY LOGIN'))
              OR EXISTS (SELECT 1 FROM sys.objects o JOIN sys.schemas s ON s.schema_id=o.schema_id
                CROSS APPLY sys.fn_my_permissions(QUOTENAME(s.name)+'.'+QUOTENAME(o.name),'OBJECT') p
                WHERE o.is_ms_shipped=0 AND o.type IN ('U','V','P','PC','FN','IF','TF','FS','FT','SN','SO')
                  AND p.permission_name IN ('UPDATE','INSERT','DELETE','EXECUTE','ALTER','CONTROL','TAKE OWNERSHIP'))
              THEN 1 ELSE 0 END
        """;
    const string Scope = """
        SELECT s.name,t.name,c.name,c.is_computed,ty.is_assembly_type,
               CASE WHEN EXISTS (SELECT 1 FROM OPENJSON(@fields) f
                    WHERE f.value COLLATE DATABASE_DEFAULT = c.name COLLATE DATABASE_DEFAULT) THEN 1 ELSE 0 END
        FROM sys.tables t
        JOIN sys.schemas s ON s.schema_id=t.schema_id
        JOIN sys.columns c ON c.object_id=t.object_id
        JOIN sys.types ty ON ty.user_type_id=c.user_type_id
        WHERE s.name=N'dbo' AND t.name=@table AND t.is_ms_shipped=0 AND t.is_external=0
        """;

    static SqlCommand Command(SqlConnection db, string sql) => new(sql, db) {CommandTimeout = 5};

    static async Task VerifySession(SqlConnection db, Target target, QueryPolicy policy, CancellationToken ct)
    {
        using (var command = Command(db, Verify))
        using (var r = await command.ExecuteReaderAsync(ct))
        {
            if (!await r.ReadAsync(ct) || r.GetString(0) != target.database ||
                r.GetString(1) != target.account || r.GetString(2) != target.account)
                throw new Rejected("session_mismatch");
            if (r.GetInt32(3) != 0) throw new Rejected("unsafe_permissions");
        }
        var fields = new HashSet<string>(StringComparer.Ordinal);
        foreach (var table in policy.Tables)
        {
            using var command = Command(db, Scope);
            command.Parameters.Add("@table", SqlDbType.NVarChar, 128).Value = table;
            command.Parameters.Add("@fields", SqlDbType.NVarChar, -1).Value =
                System.Text.Json.JsonSerializer.Serialize(policy.Columns);
            using var r = await command.ExecuteReaderAsync(ct);
            if (!r.HasRows) throw new Rejected("read_scope_denied");
            while (await r.ReadAsync(ct))
            {
                if (r.GetString(0) != "dbo" || r.GetString(1) != table) throw new Rejected("read_scope_denied");
                var name = r.GetString(2);
                if (QueryPolicy.Sensitive(name) || r.GetBoolean(3) || r.GetBoolean(4))
                {
                    if (r.GetInt32(5) != 0)
                        throw new Rejected("read_scope_denied");
                }
                else fields.Add(name);
            }
        }
        // SQL Server collations can equate different spellings. Require catalog spelling
        // for every source field, allowing explicit result aliases for ORDER BY.
        if (policy.Tables.Count > 0 && policy.Columns.Any(c => !fields.Contains(c) && !policy.Aliases.Contains(c)))
            throw new Rejected("read_scope_denied");
    }

    public static async Task<Page> Run(Query query, QueryPolicy policy, List<SqlParameter> parameters,
                                      Target target, CancellationToken ct)
    {
        var options = new SqlConnectionStringBuilder {
            DataSource = $"tcp:{target.host},{target.port}", InitialCatalog = target.database,
            UserID = target.account, Password = target.password, ApplicationName = "Komo",
            Encrypt = SqlConnectionEncryptOption.Mandatory, TrustServerCertificate = false,
            ConnectTimeout = 5, ConnectRetryCount = 0, Pooling = false, PersistSecurityInfo = false
        };
        using var db = new SqlConnection(options.ConnectionString);
        try { await db.OpenAsync(ct); }
        catch (SqlException e) when (!ct.IsCancellationRequested)
        {
            throw new Rejected(e.Number switch {
                -2 => "connection_timeout", 18456 => "authentication_failed", 4060 => "database_denied",
                _ => "connection_failed"
            });
        }
        await VerifySession(db, target, policy, ct);
        Console.WriteLine("execute");
        if (await Console.In.ReadLineAsync(ct) != "ok") throw new Rejected("query_cancelled");
        using var command = Command(db, query.sql);
        command.Parameters.AddRange(parameters.ToArray());
        using var cancel = ct.Register(command.Cancel);
        using var reader = await command.ExecuteReaderAsync(CommandBehavior.SequentialAccess, ct);
        var page = Page.Read(reader, ct);
        if (page.truncated) command.Cancel();
        else if (reader.NextResult()) throw new Rejected("unexpected_result");
        return page;
    }
}

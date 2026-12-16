using System.Data.Common;
using System.Globalization;
using System.Text.Json;
using Microsoft.Data.SqlClient;

record Page(string[] columns, string[] columnTypes, List<string?[]> rows, string? truncationReason)
{
    public string decision => "allowed";
    public bool truncated => truncationReason != null;
    public int returnedRows => rows.Count;
    public string consistency => "read_committed_per_request";
    public DateTimeOffset readAt { get; } = DateTimeOffset.UtcNow;

    const int CellLimit = 4096;
    const int PageLimit = 32768;
    public static Page Collect(string[] names, string[] types, IEnumerable<string?[]> input)
    {
        var page = new Page(names, types, [], null);
        int remaining = PageLimit - JsonSerializer.SerializeToUtf8Bytes(page).Length - 256;
        if (remaining < 0) throw new Rejected("response_too_large");
        using var rows = input.GetEnumerator();
        while (true)
        {
            string?[] row;
            try
            {
                if (!rows.MoveNext()) return page;
                if (page.rows.Count == 100) return page with {truncationReason = "rows"};
                row = rows.Current;
                if (row.Any(x => x?.Length > CellLimit)) throw new Rejected("cell_too_large");
                remaining -= JsonSerializer.SerializeToUtf8Bytes(row).Length + 1;
                if (remaining < 0) throw new Rejected("row_too_large");
            }
            catch (Rejected e) when (page.rows.Count > 0 && e.Code is "cell_too_large" or "row_too_large")
            {
                return page with {truncationReason = e.Code == "cell_too_large" ? "cell" : "bytes"};
            }
            page.rows.Add(row);
        }
    }

    public static string FormatTime(DateTime value, int scale) =>
        value.ToString("yyyy-MM-dd'T'HH:mm:ss" + Fraction(scale), CultureInfo.InvariantCulture);
    static string Fraction(int scale) => scale == 0 ? "" : "." + new string('f', scale);

    static string? Cell(SqlDataReader r, int i, string type, int scale)
    {
        if (r.IsDBNull(i)) return null;
        switch (type)
        {
            case "char": case "varchar": case "nchar": case "nvarchar": case "text": case "ntext":
                using (var reader = r.GetTextReader(i))
                {
                    var chars = new char[CellLimit + 1];
                    var n = reader.ReadBlock(chars, 0, chars.Length);
                    if (n > CellLimit) throw new Rejected("cell_too_large");
                    return new string(chars, 0, n);
                }
            case "decimal": case "numeric": return r.GetSqlDecimal(i).ToString();
            case "datetime": return FormatTime(r.GetDateTime(i), 3);
            case "smalldatetime": return FormatTime(r.GetDateTime(i), 0);
            case "datetime2": return FormatTime(r.GetDateTime(i), scale);
            case "date": return r.GetDateTime(i).ToString("yyyy-MM-dd");
            case "time": return FormatTime(DateTime.MinValue.Add(r.GetTimeSpan(i)), scale)[11..];
            case "datetimeoffset":
                var time = r.GetDateTimeOffset(i);
                return FormatTime(time.DateTime, scale) + time.ToString("zzz");
            case "bit": return r.GetBoolean(i) ? "1" : "0";
            case "bigint": case "int": case "smallint": case "tinyint": case "real": case "float":
            case "uniqueidentifier": case "money": case "smallmoney":
                return Convert.ToString(r.GetValue(i), CultureInfo.InvariantCulture);
            case "binary": case "varbinary": case "timestamp": case "rowversion": case "image":
                using (var stream = r.GetStream(i))
                {
                    var bytes = new byte[2049];
                    var n = stream.ReadAtLeast(bytes, bytes.Length, throwOnEndOfStream: false);
                    if (n > 2048) throw new Rejected("cell_too_large");
                    return Convert.ToHexString(bytes.AsSpan(0,n));
                }
            default: throw new Rejected("unsupported_type");
        }
    }

    public static Page Read(SqlDataReader reader, CancellationToken token)
    {
        if (reader.FieldCount is 0 or > 128) throw new Rejected("response_too_large");
        var schema = reader.GetColumnSchema();
        var types = schema.Select(c => c.DataTypeName!.ToLowerInvariant()).ToArray();
        var names = schema.Select(c => c.ColumnName).ToArray();
        if (names.Any(QueryPolicy.Sensitive)) throw new Rejected("read_scope_denied");
        IEnumerable<string?[]> Rows()
        {
            for (int n = 0; reader.Read(); n++)
            {
                token.ThrowIfCancellationRequested();
                if (n == 100) { yield return []; yield break; }
                var cells = new string?[types.Length];
                for (var i = 0; i < types.Length; i++)
                    cells[i] = Cell(reader, i, types[i], schema[i].NumericScale ?? 7);
                yield return cells;
            }
        }
        return Collect(names, types, Rows());
    }
}

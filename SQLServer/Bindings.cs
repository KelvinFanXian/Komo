using Microsoft.Data.SqlClient;
using System.Data;
using System.Data.SqlTypes;
using System.Globalization;
using System.Text.RegularExpressions;

record Binding(string name, string type, string? value)
{
    public static List<SqlParameter> Validate(QueryPolicy query, Binding[] bindings)
    {
        var missing = new HashSet<string>(query.Parameters, StringComparer.OrdinalIgnoreCase);
        var result = new List<SqlParameter>();
        foreach (var field in bindings)
        {
            if (!missing.Remove(field.name) || field.value?.Length > 4000) throw new Rejected("invalid_parameters");
            var kind = field.type switch {
                "bigint" => SqlDbType.BigInt, "int" => SqlDbType.Int, "nvarchar" => SqlDbType.NVarChar,
                "decimal" => SqlDbType.Decimal, "date" => SqlDbType.Date, "datetime2" => SqlDbType.DateTime2,
                "datetimeoffset" => SqlDbType.DateTimeOffset, "bit" => SqlDbType.Bit,
                _ => throw new Rejected("invalid_parameters")
            };
            var p = new SqlParameter("@" + field.name, kind);
            if (kind == SqlDbType.NVarChar) p.Size = 4000;
            if (kind is SqlDbType.DateTime2 or SqlDbType.DateTimeOffset) p.Scale = 7;
            if (field.value is not string s) p.Value = DBNull.Value;
            else try
            {
                var culture = CultureInfo.InvariantCulture;
                p.Value = kind switch {
                    SqlDbType.BigInt => long.Parse(s, NumberStyles.AllowLeadingSign, culture),
                    SqlDbType.Int => int.Parse(s, NumberStyles.AllowLeadingSign, culture),
                    SqlDbType.Bit when s is "0" or "1" => s == "1",
                    SqlDbType.Decimal when Regex.IsMatch(s, @"^-?\d+(\.\d+)?\z") => SqlDecimal.Parse(s),
                    SqlDbType.Date => DateTime.ParseExact(s, "yyyy-MM-dd", culture),
                    SqlDbType.DateTime2 => DateTime.ParseExact(s, "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF", culture),
                    SqlDbType.DateTimeOffset => DateTimeOffset.ParseExact(s, "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz", culture),
                    SqlDbType.NVarChar => s,
                    _ => throw new Rejected("invalid_parameters")
                };
            }
            catch (Exception) { throw new Rejected("invalid_parameters"); }
            result.Add(p);
        }
        if (missing.Count > 0) throw new Rejected("invalid_parameters");
        return result;
    }
}

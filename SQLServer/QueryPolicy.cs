using Microsoft.SqlServer.TransactSql.ScriptDom;
using System.Collections;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;

sealed class Rejected(string code) : Exception
{
    public readonly string Code = code;
}

// Walk every child fragment, including expressions in joins, predicates, windows and subqueries.
// Only explicitly classified ScriptDom nodes may reach the driver.
sealed class QueryPolicy
{
    static readonly HashSet<string> Functions = new(StringComparer.OrdinalIgnoreCase) {
        "COUNT", "COUNT_BIG", "SUM", "MIN", "MAX", "AVG", "ROW_NUMBER", "ISNULL",
        "LTRIM", "RTRIM", "LEN", "DATALENGTH", "DATEADD", "DATEDIFF", "DATEDIFF_BIG",
        "DATEPART", "YEAR", "MONTH", "DAY", "GETDATE", "SYSDATETIME", "ABS", "ROUND", "NULLIF"
    };
    static readonly HashSet<string> Metadata = new(StringComparer.OrdinalIgnoreCase) {
        "TABLES", "COLUMNS", "TABLE_CONSTRAINTS", "KEY_COLUMN_USAGE", "REFERENTIAL_CONSTRAINTS"
    };
    static readonly Regex PrivateField = new(
        "password|passwd|pwd|token|secret|salt|digest|hash|credential|apikey|privatekey|cookie|phone|mobile|email|telephone|contact|身份证|手机|电话|联系方式|邮箱|口令|密码|凭据|令牌|密钥",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    static readonly Regex SafeName = new(@"^[a-zA-Z_\u3400-\u9fff][a-zA-Z_0-9\u3400-\u9fff]{0,127}\z");
    public readonly HashSet<string> Tables = new(StringComparer.Ordinal);
    public readonly HashSet<string> Columns = new(StringComparer.Ordinal);
    public readonly HashSet<string> Aliases = new(StringComparer.Ordinal);
    public readonly HashSet<string> Parameters = new(StringComparer.OrdinalIgnoreCase);
    readonly HashSet<string> ctes = new(StringComparer.Ordinal);
    static Rejected Invalid() => new("unsupported_statement");
    public static bool Sensitive(string name) =>
        PrivateField.IsMatch(name.Normalize(NormalizationForm.FormKC).Replace("_", ""));

    public static QueryPolicy Parse(string text)
    {
        if (Encoding.UTF8.GetByteCount(text) > 16384 || text.Contains('\0')) throw Invalid();
        var parser = new TSql160Parser(true);
        var tree = parser.Parse(new StringReader(text), out var errors);
        if (errors.Count != 0 || tree is not TSqlScript { Batches.Count: 1 } script ||
            script.Batches[0].Statements is not [SelectStatement select] ||
            select.Into != null || select.On != null || select.OptimizerHints.Count != 0) throw Invalid();
        var ended = false;
        foreach (var t in tree.ScriptTokenStream)
        {
            if (t.TokenType is TSqlTokenType.WhiteSpace or TSqlTokenType.EndOfFile) continue;
            if (ended || t.TokenType is TSqlTokenType.Go or TSqlTokenType.SingleLineComment or
                TSqlTokenType.MultilineComment) throw Invalid();
            ended = t.TokenType == TSqlTokenType.Semicolon;
        }
        var policy = new QueryPolicy();
        if (select.WithCtesAndXmlNamespaces is {} clause)
        {
            if (clause.XmlNamespaces != null || clause.ChangeTrackingContext != null) throw Invalid();
            foreach (var cte in clause.CommonTableExpressions)
            {
                policy.Check(cte, 0);
                if (!policy.ctes.Add(cte.ExpressionName.Value)) throw Invalid();
            }
        }
        policy.Check(select.QueryExpression, 0);
        if (policy.Tables.Count > 16 || policy.Parameters.Count > 64) throw Invalid();
        return policy;
    }

    void Table(SchemaObjectName name)
    {
        var table = name.BaseIdentifier.Value;
        if (name.Identifiers.Count == 1 && ctes.Contains(table)) return;
        if (name.Identifiers.Count != 2) throw new Rejected("read_scope_denied");
        var schema = name.SchemaIdentifier.Value;
        if (schema == "INFORMATION_SCHEMA" && Metadata.Contains(table)) return;
        if (schema != "dbo" || Sensitive(table)) throw new Rejected("read_scope_denied");
        Tables.Add(table);
    }

    void Check(TSqlFragment node, int depth)
    {
        if (depth > 80) throw Invalid();
        switch (node)
        {
            case SelectScalarExpression { ColumnName.Identifier: {} alias }:
                Aliases.Add(alias.Value);
                break;
            case CommonTableExpression common:
                foreach (var column in common.Columns) Aliases.Add(column.Value);
                break;
            case NamedTableReference table:
                if (table.TableHints.Count > 0 || table.TemporalClause != null || table.TableSampleClause != null)
                    throw Invalid();
                Table(table.SchemaObject);
                break;
            case BinaryQueryExpression set:
                if (set.BinaryQueryExpressionType != BinaryQueryExpressionType.Union || !set.All) throw Invalid();
                break;
            case QualifiedJoin join:
                if (join.QualifiedJoinType is not (QualifiedJoinType.Inner or QualifiedJoinType.LeftOuter)
                    || join.JoinHint != JoinHint.None) throw Invalid();
                break;
            case FunctionCall f:
                if (f.CallTarget != null || f.FunctionName.QuoteType != QuoteType.NotQuoted ||
                    !Functions.Contains(f.FunctionName.Value)) throw Invalid();
                if (f.Parameters.Any(p => p is ColumnReferenceExpression { ColumnType: ColumnType.Wildcard })
                    && f.FunctionName.Value.ToUpperInvariant() is not ("COUNT" or "COUNT_BIG")) throw Invalid();
                break;
            case ColumnReferenceExpression col:
                if (col.ColumnType == ColumnType.Wildcard && col.MultiPartIdentifier == null) break;
                if (col.ColumnType != ColumnType.Regular || col.MultiPartIdentifier.Identifiers.Count is < 1 or > 2)
                    throw Invalid();
                var field = col.MultiPartIdentifier.Identifiers.Last().Value;
                if (Sensitive(field)) throw new Rejected("read_scope_denied");
                Columns.Add(field);
                break;
            case Identifier id:
                if (!SafeName.IsMatch(id.Value) || id.QuoteType == QuoteType.DoubleQuote) throw Invalid();
                break;
            case VariableReference variable:
                if (!Regex.IsMatch(variable.Name, @"^@[a-zA-Z_][a-zA-Z0-9_]{0,63}\z")) throw Invalid();
                Parameters.Add(variable.Name[1..]);
                break;
            case QuerySpecification or QueryParenthesisExpression
                or SelectScalarExpression or IdentifierOrValueExpression or TopRowFilter
                or FromClause or SchemaObjectName or MultiPartIdentifier or QueryDerivedTable
                or WhereClause or BooleanComparisonExpression or BooleanBinaryExpression
                or BooleanNotExpression or BooleanParenthesisExpression or BooleanIsNullExpression
                or BooleanTernaryExpression or InPredicate or LikePredicate or ExistsPredicate
                or ScalarSubquery or GroupByClause or ExpressionGroupingSpecification
                or HavingClause or OrderByClause or ExpressionWithSortOrder or OverClause
                or SearchedCaseExpression or SearchedWhenClause or SimpleCaseExpression or SimpleWhenClause
                or BinaryExpression or UnaryExpression or ParenthesisExpression or CoalesceExpression
                or NullIfExpression or ConvertCall or CastCall or SqlDataTypeReference
                or StringLiteral or IntegerLiteral or NumericLiteral or RealLiteral or NullLiteral or MaxLiteral:
                break;
            default: throw Invalid();
        }
        foreach (var property in node.GetType().GetProperties(BindingFlags.Instance | BindingFlags.Public))
        {
            if (property.Name == nameof(TSqlFragment.ScriptTokenStream) || property.GetIndexParameters().Length != 0)
                continue;
            var value = property.GetValue(node);
            if (value is TSqlFragment child) Check(child, depth + 1);
            else if (value is IEnumerable children and not string)
                foreach (var fragment in children.OfType<TSqlFragment>())
                {
                    if (node is FunctionCall date && date.FunctionName.Value.ToUpperInvariant() is
                        "DATEADD" or "DATEDIFF" or "DATEDIFF_BIG" or "DATEPART" &&
                        fragment == date.Parameters.FirstOrDefault() &&
                        fragment is ColumnReferenceExpression { MultiPartIdentifier.Identifiers.Count: 1 } unit &&
                        Regex.IsMatch(unit.MultiPartIdentifier.Identifiers[0].Value,
                            @"^(year|quarter|month|day|week|hour|minute|second|millisecond|microsecond|nanosecond)$",
                            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)) continue;
                    Check(fragment, depth + 1);
                }
        }
    }
}

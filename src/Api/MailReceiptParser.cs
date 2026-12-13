using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using HtmlAgilityPack;
using MimeKit;

namespace ReceiptImport;

public sealed record Item(string Name, decimal Quantity, long Price, long Sum);
public sealed record Receipt(string Format, string Fn, string Fd, string Fp, string PurchasedAt,
    int Operation, long Total, List<Item> Items)
{
    public string Key => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes($"{Fn}|{Fd}|{Fp}")));
}
public sealed record ParseResult(Receipt? Receipt, string Status);

public static class ReceiptParser
{
    public const int MaxBytes = 10 * 1024 * 1024;
    static readonly CultureInfo Culture = CultureInfo.InvariantCulture;
    static bool Matches(string value, string pattern) => Regex.IsMatch(value, pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    public static ParseResult ParseEmail(Stream input)
    {
        using var buffer = new MemoryStream();
        var chunk = new byte[8192];
        int size;
        while ((size = input.Read(chunk)) > 0)
        {
            if (buffer.Length + size > MaxBytes) return new(null, "size-limit");
            buffer.Write(chunk, 0, size);
        }
        buffer.Position = 0;
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            using var message = MimeMessage.Load(new ParserOptions { MaxMimeDepth = 20 }, buffer, timeout.Token);
            var html = new List<string>();
            var pending = new Stack<MimeEntity>();
            if (message.Body is not null) pending.Push(message.Body);
            int count = 0;
            while (pending.TryPop(out var part))
            {
                if (++count > 100) return new(null, "part-limit");
                if (part is Multipart multi) foreach (var child in multi) pending.Push(child);
                else if (part is TextPart text && text.IsHtml && !part.IsAttachment) html.Add(text.Text);
            }
            return html.Count == 1 ? ParseHtml(html[0]) : new(null, "unsupported-mime");
        }
        catch (Exception e) when (e is FormatException or ArgumentException or OperationCanceledException)
        { return new(null, "invalid-mime"); }
    }

    public static ParseResult ParseHtml(string html)
    {
        if (html.Length > MaxBytes) return new(null, "size-limit");
        try
        {
            var doc = new HtmlDocument { OptionMaxNestedChildNodes = 100 };
            // HAP reports its nesting limit using System.Exception, not FormatException.
            try { doc.LoadHtml(html); }
            catch (Exception e) when (e.GetType() == typeof(Exception)) { return new(null, "html-review"); }
            var lines = doc.DocumentNode.Descendants().Where(n => n.NodeType == HtmlNodeType.Text
                && !n.Ancestors().Any(a => a.Name is "script" or "style"))
                .Select(n => HtmlEntity.DeEntitize(n.InnerText).Replace('\u00a0', ' ').Trim())
                .Where(s => s.Length > 0).ToList();
            if (lines.Count > 20000) return new(null, "html-limit");
            var magnit = lines.Contains("НАИМ. ПР.") && lines.Contains("СУММА ПР.") && lines.Contains("ИТОГО:");
            var pyaterochka = lines.Contains("Цена * Кол") && lines.Contains("Итог");
            if (magnit == pyaterochka) return new(null, "unsupported-format");
            if (!lines.Any(s => s.Equals("ПРИХОД", StringComparison.OrdinalIgnoreCase))
                || lines.Any(s => s.Contains("ВОЗВРАТ", StringComparison.OrdinalIgnoreCase)
                    || s.Equals("РАСХОД", StringComparison.OrdinalIgnoreCase))) return new(null, "operation-review");
            string Value(string label)
            {
                var indices = lines.Select((s, i) => (s, i)).Where(p => p.s == label).Select(p => p.i).ToArray();
                if (indices.Length != 1 || indices[0] + 1 >= lines.Count) throw new FormatException();
                return lines[indices[0] + 1];
            }
            string Fiscal(string label, bool drive = false)
            {
                var raw = Value(label);
                if (!Matches(raw, drive ? @"\A[0-9]{16}\z" : @"\A[0-9]{1,20}\z")) throw new FormatException();
                return raw.TrimStart('0') is { Length: > 0 } number ? number : "0";
            }
            var dateCandidates = lines.Select(s => s.Replace(" | ", " "))
                .Where(s => Matches(s, @"\A[0-9]{2}\.[0-9]{2}\.[0-9]{4} [0-9]{2}:[0-9]{2}\z")).ToArray();
            if (dateCandidates.Length != 1 || !DateTime.TryParseExact(dateCandidates[0], "dd.MM.yyyy HH:mm", Culture,
                DateTimeStyles.None, out var date)) return new(null, "date-review");
            var total = Money(Value(magnit ? "ИТОГО:" : "Итог"));
            var items = new List<Item>();
            if (magnit)
            {
                var start = lines.IndexOf("СУММА ПР.") + 1;
                var end = lines.IndexOf("ИТОГО:");
                if (start >= end) throw new FormatException();
                for (int i = start; i + 3 < end; i++)
                {
                    if (!Matches(lines[i + 1], @"\A[0-9]+(?:[.,][0-9]+)?\z")
                        || !Matches(lines[i + 2], @"\A[0-9]+[.,][0-9]{2}\z")
                        || !Matches(lines[i + 3], @"\A[0-9]+[.,][0-9]{2}\z")) continue;
                    items.Add(new(lines[i], Quantity(lines[i + 1]), Money(lines[i + 2]), Money(lines[i + 3])));
                    i += 3;
                }
                // Every supported row has a VAT label; do not silently omit a malformed zero-price row.
                var taxRows = lines.Skip(start).Take(end - start).Count(s => Matches(s, @"\AНДС [0-9]+%\z"));
                if (taxRows != items.Count) return new(null, "item-review");
            }
            else
            {
                for (int i = 1; i + 1 < lines.Count; i++)
                {
                    if (lines[i] != "Цена * Кол") continue;
                    var m = Regex.Match(lines[i + 1], @"\A([0-9]+[.,][0-9]{2})\s*\*\s*([0-9]+(?:[.,][0-9]+)?)\s+.+?\s*=\s*([0-9]+[.,][0-9]{2})\z",
                        RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));
                    if (!m.Success) return new(null, "item-review");
                    items.Add(new(lines[i - 1], Quantity(m.Groups[2].Value), Money(m.Groups[1].Value), Money(m.Groups[3].Value)));
                }
            }
            if (items.Count is 0 or > 200 || items.Any(i => i.Name.Length > 500 || !i.Name.Any(char.IsLetter) || i.Quantity <= 0)
                || items.Sum(i => i.Sum) != total) return new(null, "total-mismatch");
            if (items.Any(i => decimal.Round(i.Price * i.Quantity, 0, MidpointRounding.AwayFromZero) != i.Sum))
                return new(null, "price-review");
            var receipt = new Receipt(magnit ? "magnit-html-v1" : "pyaterochka-html-v1",
                Fiscal(magnit ? "N ФН:" : "ФН", true), Fiscal(magnit ? "N ФД:" : "ФД"),
                Fiscal(magnit ? "ФП" : "ФПД"), date.ToString("yyyy-MM-ddTHH:mm", Culture), 1, total, items);
            return new(receipt, "validated");
        }
        catch (Exception e) when (e is FormatException or OverflowException or ArgumentException or RegexMatchTimeoutException)
        { return new(null, "format-review"); }
    }

    static decimal Quantity(string value)
    {
        if (!Matches(value, @"\A[0-9]{1,10}(?:[.,][0-9]{1,6})?\z")) throw new FormatException();
        return decimal.Parse(value.Replace(',', '.'), NumberStyles.AllowDecimalPoint, Culture);
    }
    static long Money(string value)
    {
        if (!Matches(value, @"\A[0-9]{1,12}[.,][0-9]{2}\z")) throw new FormatException();
        return checked((long)(decimal.Parse(value.Replace(',', '.'), NumberStyles.AllowDecimalPoint, Culture) * 100));
    }
}

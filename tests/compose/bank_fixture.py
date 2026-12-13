"""Build a text PDF with synthetic RUB statement rows and an explicit Unicode map."""

def statement_pdf(rows, *, extra="", debits_override=None, booked_on="01.12.2026"):
    debits = sum(-amount for _, amount, _ in rows if amount < 0)
    credits = sum(amount for _, amount, _ in rows if amount > 0)

    def rubles(amount):
        return f"{amount // 100},{amount % 100:02d}"

    lines = ["Справка о движении средств"]
    for time, amount, description in rows:
        charge = ("+" if amount > 0 else "-") + rubles(abs(amount))
        lines += [f"{booked_on}    {booked_on}    {charge} ₽    {charge} ₽    {description}    —",
                  f"{time}    {time}"]
    lines += [f"Пополнения: {rubles(credits)} ₽",
              f"Расходы: {rubles(debits if debits_override is None else debits_override)} ₽"]
    mapping = {" ": 32}
    for char in sorted(set("".join(lines)) - {" "}):
        mapping[char] = 32 + len(mapping)
    pairs = "\n".join(f"<{code:02X}> <{ord(char):04X}>" for char, code in mapping.items())
    cmap = f"""/CIDInit /ProcSet findresource begin
12 dict begin
begincmap
/CMapName /FixtureUnicode def
/CMapType 2 def
1 begincodespacerange
<00> <FF>
endcodespacerange
{len(mapping)} beginbfchar
{pairs}
endbfchar
endcmap
CMapName currentdict /CMap defineresource pop
end
end
""".encode("ascii")
    text = "BT /F1 8 Tf 36 750 Td 15 TL\n" + "\n".join(
        f"<{bytes(mapping[char] for char in line).hex()}> Tj T*" for line in lines) + "\nET"

    def stream(data):
        return f"<< /Length {len(data)} >>\nstream\n".encode() + data + b"\nendstream"

    objects = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 800 842] /Resources << /Font << /F1 4 0 R >> >> /Contents 6 0 R >>",
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Courier /ToUnicode 5 0 R >>",
               stream(cmap), stream(text.encode("ascii"))]
    pdf = bytearray(b"%PDF-1.4\n%" + extra.encode("ascii") + b"\n")
    offsets = []
    for index, obj in enumerate(objects, 1):
        offsets.append(len(pdf))
        pdf += f"{index} 0 obj\n".encode() + obj + b"\nendobj\n"
    xref = len(pdf)
    pdf += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    pdf += "".join(f"{offset:010d} 00000 n \n" for offset in offsets).encode()
    pdf += f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    return bytes(pdf)

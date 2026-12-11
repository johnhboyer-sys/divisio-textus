# OCR only (parked, after the beta)

Deleted branch claude/keep-as-they-are-later (tip c3f0725, 2026-10-23). Its note:

Not for 0.9 (John, 2026-10-23: "let's leave this for after beta").
Replaces Add text only. Every page is read again and no old text is kept:
Quartz garbles OCRmyPDF's text when it copies a page. A page with text that
shows one scan image gets that image back unchanged; other pages with text
are redrawn losslessly at the scan's resolution. 164 tests pass.

Why it is parked: rewriting through Quartz makes files grow (layered scans
x6.7, born-digital x30, CCITT/JBIG2 copies +60-80%). The plan is to edit the
source PDF in place instead (incremental update): keep every image stream as
stored, delete only invisible text, append the new text layer.

Open Codex findings on this version: lift check uses gray with a 48-level
tolerance (a pale stamp could be dropped); ICC profiles not kept on lifted
images; ocr off keeps old text; a page whose text can't be extracted is
treated as having none; redraws use the OCR resolution (max 600 DPI).



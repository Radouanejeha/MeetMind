"""Generates realistic test documents for MeetMind RAG integration tests.
Usage: python make_fixtures.py <output_dir>"""
import sys, os
from docx import Document
from openpyxl import Workbook
from pptx import Presentation
from reportlab.lib.pagesizes import A4
from reportlab.pdfgen import canvas
from PIL import Image, ImageDraw, ImageFont

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

# DOCX with headings and a table
d = Document()
d.add_heading("Mobile Banking Incident Policy", 0)
d.add_heading("Escalation", level=1)
d.add_paragraph("Any increase of the transaction failure rate above 2 percent must be escalated to the Head of Digital Channels within 4 hours.")
d.add_heading("Error code ownership", level=1)
t = d.add_table(rows=3, cols=2)
for r, (a, b) in enumerate([("Error code", "Owner team"), ("E1043 card authorisation timeout", "Card Processing"), ("E2210 OTP not delivered", "Messaging Gateway")]):
    t.cell(r, 0).text, t.cell(r, 1).text = a, b
d.save(os.path.join(out, "incident_policy.docx"))

# XLSX transaction data
wb = Workbook(); ws = wb.active; ws.title = "October"
ws.append(["Channel", "Transaction type", "Transactions", "Failures"])
ws.append(["Android", "Card payment", 120000, 4320])
ws.append(["iOS", "Card payment", 95000, 950])
ws.append(["Android", "Transfer", 80000, 640])
wb.save(os.path.join(out, "transactions_october.xlsx"))

# PPTX
p = Presentation()
s = p.slides.add_slide(p.slide_layouts[1])
s.shapes.title.text = "Q4 Release Plan"
s.placeholders[1].text = "Android app version 7.2 ships the new card payment SDK on 3 October."
s2 = p.slides.add_slide(p.slide_layouts[1])
s2.shapes.title.text = "Risks"
s2.placeholders[1].text = "The card payment SDK upgrade may increase authorisation timeouts on older Android devices."
p.save(os.path.join(out, "release_plan.pptx"))

# Text PDF, 2 pages
c = canvas.Canvas(os.path.join(out, "sla_report.pdf"), pagesize=A4)
c.drawString(72, 760, "Service Level Report - Mobile Banking")
c.drawString(72, 740, "Availability target is 99.9 percent per month.")
c.showPage()
c.drawString(72, 760, "Page two: The September availability was 99.95 percent.")
c.save()

# Scanned PDF (image only) to exercise OCR
img = Image.new("RGB", (1700, 2200), "white")
draw = ImageDraw.Draw(img)
try:
    font = ImageFont.truetype("/System/Library/Fonts/Supplemental/Arial.ttf", 46)
except Exception:
    font = ImageFont.load_default()
draw.text((120, 200), "Scanned memo: the vendor contract for the", fill="black", font=font)
draw.text((120, 270), "OTP messaging gateway expires in December.", fill="black", font=font)
img.save(os.path.join(out, "scanned_memo.pdf"), "PDF", resolution=200)
print("fixtures written")

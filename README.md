# NightFrame

**Free Windows 10 / 11 game optimizer for FiveM, VALORANT and PUBG.**
**by NiGhTDaS** · v3.1

NightFrame is a single `.bat` file with a simple window: one click to tune Windows and FiveM for smoother frames and lower input lag.
Every change is backed up first, and **Restore all** puts everything back.

---

## ภาษาไทย

### ดาวน์โหลด
1. กดไฟล์ **NightFrame.bat** ด้านบน แล้วกดปุ่ม **Download raw file** (ลูกศรลงมุมขวา)
2. ดับเบิลคลิก `NightFrame.bat` แล้วกด **Yes** ตอน Windows ขอสิทธิ์ Admin
   - ถ้าขึ้นหน้าจอสีฟ้า "Windows protected your PC" ให้กด **More info → Run anyway** (เป็นเพราะไฟล์ดาวน์โหลดมาจากเน็ต)

### ใช้งาน
| อยากทำอะไร | กดตรงไหน |
|---|---|
| เล่น FiveM ให้ลื่นที่สุด | หน้า **Home → ONE-CLICK FiveM** (ปิด FiveM ก่อนกด) |
| เล่น VALORANT / PUBG ให้ลื่น หน่วงน้อย | หน้า **Home → Valorant / PUBG** แล้วตั้งค่าในเกมตามรายงาน |
| ปรับเครื่องสำหรับทุกเกม | หน้า **Home → Optimize this PC** |
| ดู CPU / RAM / GPU สดๆ | เมนู **Live monitor** |
| เช็กว่าแรมเปิด XMP หรือยัง | **Home → CPU & RAM** |
| เจอไฟล์ .reg "เพิ่ม FPS" มาก่อน | **Home → Old tweaks** (บอกว่าอันไหนจริง อันไหนทำให้ช้า) |
| ไม่ชอบ อยากคืนค่า | ซ้ายล่าง **Restore all** แล้วรีสตาร์ท |

กดครั้งเดียวพอ ไม่ต้องกดทุกครั้งที่เล่น

### ปลอดภัยไหม
- สร้าง **System Restore point** และเก็บ backup ทุกค่าที่เปลี่ยนไว้ใน `C:\ProgramData\NightFrame\Backups`
- **ไม่ปิด** Windows Defender, Windows Update, ไฟร์วอลล์ หรือระบบป้องกันความปลอดภัยใดๆ
- **ไม่แตะ anti-cheat:** ไม่ยุ่งกับเกมที่เปิดอยู่ ไม่แก้ไฟล์เกม และล็อก service ของ Vanguard / BattlEye / EasyAntiCheat / FACEIT ไว้ไม่ให้ปิด
- **ไม่ลบ** ไฟล์ของคุณ ไฟล์ที่ต้องเอาออก (เช่น ReShade) จะถูกย้ายไปเก็บไว้
- ค่ากราฟิกที่คุณปรับเองในเกมจะถูกเก็บไว้ เว้นแต่คุณเลือกเอง
- โค้ดทั้งหมดอยู่ในไฟล์เดียว เปิดอ่านด้วย Notepad ได้

---

## English

### Download
1. Open **NightFrame.bat** above and press **Download raw file**.
2. Double-click it and accept the administrator prompt.
   If SmartScreen says "Windows protected your PC", choose **More info → Run anyway**.

### What it does
- **ONE-CLICK FiveM** – Windows gaming tweaks, CPU boost, input-lag tweaks, FiveM graphics preset, high priority for the game, RAM clean-up, then starts FiveM.
- **Valorant / PUBG** – all recommended tweaks, plus high priority at launch, high-performance GPU and true exclusive fullscreen for both games; checks TPM 2.0 / Secure Boot for Vanguard and lists the best in-game settings. Anti-cheat safe: it never touches the running game, its files, or Vanguard / BattlEye services.
- **Optimize this PC** – applies only the tweaks recommended for *your* hardware and Windows version.
- **Live monitor** – every CPU thread (P-cores / E-cores), real clock speed, RAM map, GPU load and the game you are playing.
- **Old tweaks check** – finds leftovers of "FPS boost" `.reg` packs and tells you which ones do nothing and which make things worse (and fixes those).
- **Services** – turns off unneeded Windows services from a curated, safe list.
- **Restore all** – undoes everything NightFrame changed.

### Requirements
Windows 10 or 11 (64-bit), administrator rights. Nothing to install.

### Notes
- NightFrame is a fan-made tool. It is not affiliated with Cfx.re, FiveM, Rockstar Games, Riot Games, KRAFTON, AMD, Intel or NVIDIA.
- It changes Windows settings. Results differ per PC; use **Restore all** if you do not like the result.
- Free to download and use. Please do not re-upload or sell it as your own – credit **NiGhTDaS**.

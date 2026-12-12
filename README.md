# Slide Remote

Control PowerPoint on a Windows computer from your phone. Nothing to install on the phone or the computer.

<img src="docs/preview.png" alt="Slide Remote on a phone" width="300">

## Set up a computer

1. **Download** the latest version: [**SlideRemote.zip**](https://github.com/Area-53-Website/slide-remote/archive/refs/heads/main.zip)
2. Right-click the zip, choose **Properties**, tick **Unblock**, click **OK** (skip if there's no Unblock box).
3. Right-click the zip and choose **Extract All**. Put the folder somewhere easy, like the Desktop.
4. Open the folder and double-click **Allow phones to connect (run once).bat**, then click **Yes**. This lets phones through Windows Firewall (once per computer).
5. Double-click **Start Slide Remote.bat**.
   - "Windows protected your PC": click **More info**, then **Run anyway**.
6. A page with a QR code opens. Scan it with your phone camera. Your phone is now the remote.
   - If the phone warns "This site doesn't support a secure connection", tap **Continue to site**. That's expected: the remote runs on your own computer over your Wi-Fi.

Phone and computer must be on the same Wi-Fi. "This site can't be reached" on the phone almost always means step 4 was skipped. At venues that block this, turn on your phone's hotspot and connect the computer to it.

Full instructions and troubleshooting are in [READ ME FIRST.txt](READ%20ME%20FIRST.txt). To try it without PowerPoint, double-click **Try the Demo (no PowerPoint needed).bat**.

## What it does

- **Next / Back** buttons, or swipe on the slide
- Current slide, next slide and **speaker notes** on the phone
- **Live view** while presenting: animations and color changes show on the phone as they happen on the big screen
- Start the slideshow (from the beginning or current slide), end it, **black / white screen**
- **Laser pointer** and **pen** (touch the slide on the phone, it shows on the big screen)
- Phone as a **touchpad** mouse
- **Jump to any slide** from thumbnails
- **Timer** with buzz alerts at 5 min, 1 min and time up
- **Any-app mode**: works like a USB clicker for Google Slides, PDFs, Canva and more
- 6-digit **pairing code** so others on the same Wi-Fi can't take over; nothing goes over the internet

## Requirements

- Windows 10 or 11 with PowerPoint 2013 or newer (including Microsoft 365)
- Any phone with a web browser (iPhone or Android)

## How it works (for the curious)

`app/SlideRemote.ps1` is a small web server written in Windows PowerShell (built into Windows). It controls PowerPoint through its automation interface and serves the remote (`app/web/`) to phones on the same network. Start it with `-Demo` for a pretend presentation, `-Port 9000` for a different port, or `-NewCode` for a new pairing code.

The QR code is drawn with [QR Code Generator for JavaScript](https://github.com/kazuhikoarase/qrcode-generator) by Kazuhiko Arase (MIT license).

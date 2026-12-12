# Slide Remote

Control PowerPoint on a Windows computer from your phone. Nothing to install on the phone or the computer.

<img src="docs/preview.png" alt="Slide Remote on a phone" width="300">

## Put it on a computer

You can set it up on any Windows computer that has PowerPoint, and you don't need a GitHub account. On that computer:

1. **Download it.** On this page, click the green **Code** button, then **Download ZIP**. Or use this link: [**slide-remote-main.zip**](https://github.com/Area-53-Website/slide-remote/archive/refs/heads/main.zip)
2. **Unblock it** (stops Windows warnings later). Right-click the zip, choose **Properties**, tick **Unblock**, click **OK**. Skip this if there's no Unblock box.
3. **Unzip it.** Right-click the zip and choose **Extract All**, then **Extract**. You get a folder called **slide-remote-main**. You can move it anywhere, like the Desktop.
   - Don't double-click the files while they're still inside the zip. Extract first, or they won't work.
4. **First time only:** in that folder, double-click **Allow phones to connect (run once).bat** and click **Yes** when Windows asks for permission. This lets phones through Windows Firewall.
5. **Start it:** double-click **Start Slide Remote.bat**. A black window shows a 6-digit pairing code, and a page with a QR code opens in the browser. Keep the black window open while you present (minimizing it is fine).
6. **On your phone:** join the same Wi-Fi as the computer and scan the QR code with the camera. That's it. Your phone is now the remote. (If you type the web address in by hand instead, the phone asks for the 6-digit code.)

To try it without PowerPoint, double-click **Try the Demo (no PowerPoint needed).bat** instead of step 5.

### Every time you present

1. Open your presentation in PowerPoint.
2. Double-click **Start Slide Remote.bat**.
3. Open the remote on your phone (scan the QR code again, or use the home-screen icon if you added one).
4. Press **Start** on your phone.

### Things you might run into

- **"Windows protected your PC" (blue box):** Windows shows this for files downloaded from the internet. Click **More info**, then **Run anyway**. It's only asked the first time.
- **Step 4 needs an administrator account on that computer.** On a shared computer you may not have one. If not, ask whoever manages the computer to do step 4 once. After that, anyone can use step 5.
- **Phone says "This site doesn't support a secure connection":** tap **Continue to site**. That's normal: the remote runs on your own computer over your Wi-Fi, not the internet.
- **Phone says "This site can't be reached":** step 4 was skipped, or the phone is on a different Wi-Fi (or on mobile data). At places where the Wi-Fi blocks this, turn on your phone's hotspot and connect the computer to it.

### Updating to a new version

Download and extract the zip again (steps 1-3), and copy the new files over the old folder. Start it again, then refresh the page on your phone. You don't need to do step 4 again.

Full instructions and troubleshooting are in [READ ME FIRST.txt](READ%20ME%20FIRST.txt).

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

System Cleaner
A small Mac app that helps you free disk space and memory on a slow Mac. It shows you what it found and lets you decide.

It will not make an old Mac new. It helps most when your disk is nearly full or big apps are using a lot of memory.

What you need
A Mac with Apple silicon (M series or A series chip). The build script does not make an Intel version.
macOS 14 or newer. It has only been tested on one Mac, with 8 GB of memory and macOS 27.
Install
Open the Terminal app and install Apple's free developer tools (skip this if you already have them):

xcode-select --install
On this GitHub page, press Code, then Download ZIP. Open the ZIP.

In Terminal, type bash and a space, drag the file Build System Cleaner.command into the window, and press Return.

The app is built on your own Mac, put in the Applications folder inside your home folder, and opened.

Cleaning files
Button	What it looks for
Quick	Caches and logs
Normal	Quick, plus old installers in Downloads and developer files
Deep	Normal, plus files left behind by deleted apps, then the Memory screen
MAX	Deep, plus your own files over 100 MB, then the Memory screen
Files are moved to the Bin, not deleted. You can put them back.
It asks before moving anything.
Only Empty Bin deletes for good, after a warning. It deletes everything in your Bin.
"Leftovers" are a best guess, so they start unticked. Check each one.
Disk space is only freed after you empty the Bin.

Cleaning memory
Clean memory restarts idle macOS helpers, then clears saved files from memory. macOS asks for your password for the second part. You can cancel it.

You can also choose to restart or close apps. It asks first.

Chrome, Brave, Edge and Vivaldi can be restarted with their tabs brought back. Save your work first: text you typed but did not send can be lost.
The Override button can quit some background programs, or start a log out or restart. Read its warning.
Be realistic: memory cleaning often frees very little. macOS manages memory well by itself, and saved files fill up again as you use your Mac. Restarting or closing a big app is what helps.

Permissions and privacy
macOS may ask you to let System Cleaner:

look in your Downloads, Desktop and Documents folders
control your browser, to read tab addresses and bring the tabs back
control Finder, to empty the Bin
The app sends nothing over the internet. While a browser restarts, its tab addresses are saved in a file on your Mac, which is removed once the tabs are back.

Use it at your own risk, and keep a backup of anything important.

Run the tests
xcrun swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 CleanerCore.swift MemoryCleaner.swift Tests/Tests.swift -o /tmp/sc-tests && /tmp/sc-tests

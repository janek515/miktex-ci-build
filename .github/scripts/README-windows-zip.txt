MiKTeX for Windows (x64) - unofficial CI build
===============================================

Requirements
------------
- Windows 10 or newer, x64.
- Microsoft Visual C++ Redistributable 2015-2022 (x64). It is NOT included:
  https://aka.ms/vs/17/release/vc_redist.x64.exe

Programs are in  miktex\bin\x64 . This zip contains no TeX packages yet.

First-time setup
----------------
Open a command prompt in  miktex\bin\x64  and run:

  miktex packages update-package-database
  miktex packages upgrade basic
  miktex links install
  miktex fndb refresh

Then add  <this folder>\miktex\bin\x64  to your PATH, or start
miktex-console.exe and finish the setup there.

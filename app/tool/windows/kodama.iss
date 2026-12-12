; Kodama installer for Windows (M7b, experimental): Kodama-Setup-windows.exe.
; Built by tool/build_release_windows.ps1:  ISCC /DAppVersion=1.0.0 /DSourceDir=<flutter Release dir> /DOutputDir=<dist> kodama.iss
; Per-user install (no admin rights): %LOCALAPPDATA%\Programs\Kodama. The app installs Python, the engine's packages and
; ffmpeg itself on first run, into %APPDATA%\Kodama\runtime (lib/core/engine/runtime.dart).

#ifndef AppVersion
  #define AppVersion "1.0.7"
#endif

[Setup]
AppId={{5B8E2C4A-7D1F-4E3B-9A62-0C4D8F1E7A35}
AppName=Kodama
AppVersion={#AppVersion}
AppVerName=Kodama {#AppVersion}
AppPublisher=Rahul Agarwal
AppPublisherURL=https://github.com/rahul-connect/kodama
AppComments=Emotion-aware video dubbing
DefaultDirName={localappdata}\Programs\Kodama
DefaultGroupName=Kodama
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir={#OutputDir}
OutputBaseFilename=Kodama-Setup-windows
SetupIconFile={#SourceDir}\..\..\..\..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\Kodama.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
; A running Kodama is closed first (it stops its engine; GPU runs go on and are picked up again).
CloseApplications=yes
RestartApplications=no

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Kodama"; Filename: "{app}\Kodama.exe"
Name: "{autodesktop}\Kodama"; Filename: "{app}\Kodama.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Kodama.exe"; Description: "{cm:LaunchProgram,Kodama}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
; M7d: the app removes what it added itself (its folder with the tools, jobs, voices and settings, its Credential
; Manager items, the helper models) — the same code as Settings → Uninstall Kodama. Dubbed videos stay.
Filename: "{app}\Kodama.exe"; Parameters: "--uninstall"; Flags: runhidden waituntilterminated; RunOnceId: "KodamaCleanup"

[UninstallDelete]
; In case the app could not run: its tools and data folder (the user's dubbed videos are elsewhere and stay).
Type: filesandordirs; Name: "{userappdata}\Kodama"

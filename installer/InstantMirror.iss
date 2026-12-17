#define MyAppName "Instant Mirror"
#ifndef AppVersion
  #define AppVersion "1.0.3"
#endif
#define MyAppExeName "instant_mirror.exe"

[Setup]
AppId={{6D2C9C68-1A42-4E47-98A4-7D4E4B61F132}
AppName={#MyAppName}
AppVersion={#AppVersion}
AppPublisher=PLAYit
DefaultDirName={autopf}\Instant Mirror
DefaultGroupName=Instant Mirror
DisableProgramGroupPage=yes
OutputDir=..\release-output
OutputBaseFilename=Instant-Mirror-Setup
ArchitecturesInstallIn64BitMode=x64
ArchitecturesAllowed=x64
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\{#MyAppExeName}

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional shortcuts:"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Instant Mirror"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\Instant Mirror"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "Launch Instant Mirror"; Flags: postinstall nowait skipifsilent

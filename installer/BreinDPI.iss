#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif

[Setup]
AppId={{B09DA6FC-2B62-48C8-88C9-2DB150B8B8A1}
AppName=BreinDPI
AppVersion={#AppVersion}
AppVerName=BreinDPI {#AppVersion}
AppPublisher=BreinDPI contributors
DefaultDirName={autopf}\BreinDPI
DefaultGroupName=BreinDPI
UninstallDisplayName=BreinDPI
UninstallDisplayIcon={app}\BreinDPI.exe
OutputDir=..\installer-output
OutputBaseFilename=BreinDPI_Setup
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
PrivilegesRequired=admin
DisableProgramGroupPage=yes
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
VersionInfoCompany=BreinDPI
VersionInfoProductName=BreinDPI
VersionInfoDescription=BreinDPI installer

[Languages]
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Создать ярлык на рабочем столе"; GroupDescription: "Дополнительные значки:"; Flags: unchecked

[Files]
Source: "..\publish\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\BreinDPI"; Filename: "{app}\BreinDPI.exe"
Name: "{autodesktop}\BreinDPI"; Filename: "{app}\BreinDPI.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\BreinDPI.exe"; Description: "Запустить BreinDPI"; Flags: postinstall nowait skipifsilent

Unicode true
!include "MUI2.nsh"
!include "x64.nsh"
!include "LogicLib.nsh"
!include "WinVer.nsh"
!ifndef VERSION
!define VERSION "0.4.0"
!endif
!ifndef PAYLOAD
!define PAYLOAD "publish"
!endif
!ifndef ARTIFACT
!define ARTIFACT "Zvukopis-${VERSION}-windows-x64.exe"
!endif
!define REGKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\Zvukopis"
Name "Звукопись"
OutFile "${ARTIFACT}"
RequestExecutionLevel user
InstallDir "$LOCALAPPDATA\Programs\Zvukopis"
SetCompressor /SOLID zlib
VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "Звукопись"
VIAddVersionKey "FileDescription" "Zvukopis Setup"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "Звукопись"
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\app\Zvukopis.exe"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Russian"
!insertmacro MUI_LANGUAGE "English"
LangString busy ${LANG_RUSSIAN} "Завершите запись и закройте Звукопись перед установкой или удалением."
LangString busy ${LANG_ENGLISH} "Finish recording and close Zvukopis before installing or uninstalling."
LangString failed ${LANG_RUSSIAN} "Установка не завершена. Проверьте свободное место и права на папку приложения. Медиатека сохранена."
LangString failed ${LANG_ENGLISH} "Setup could not finish. Check free space and permissions. Your library has been preserved."
!include "update.nsh"

!macro CheckRunning
  System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\ru.zvukopis.windows.running") p.r0'
  ${If} $0 != 0
    System::Call 'kernel32::CloseHandle(p r0)'
    MessageBox MB_ICONEXCLAMATION|MB_OK "$(busy)" /SD IDOK
    Abort
  ${EndIf}
!macroend

Function .onInit
  ${IfNot} ${RunningX64}
  ${OrIfNot} ${AtLeastWin10}
    MessageBox MB_OK|MB_ICONSTOP "Windows 10/11 x64 required." /SD IDOK
    Abort
  ${EndIf}
  StrCpy $INSTDIR "$LOCALAPPDATA\Programs\Zvukopis"
  !insertmacro SerializeSetup
  Call AwaitExit
  !insertmacro CheckRunning
FunctionEnd

Section
  SetShellVarContext current
  SetRegView 64
  SetOverwrite on
  CreateDirectory "$INSTDIR"
  ; Repair a power interruption between the two same-volume moves before
  ; recycling any prior backup. A directory without our marker is never ours.
  IfFileExists "$INSTDIR\app\*.*" prepare
  IfFileExists "$INSTDIR\previous\.zvukopis" 0 prepare
  ClearErrors
  Rename "$INSTDIR\previous" "$INSTDIR\app"
  IfErrors fail
  prepare:
  IfFileExists "$INSTDIR\staging\*.*" 0 +3
    IfFileExists "$INSTDIR\staging\.zvukopis" 0 fail
    RMDir /r "$INSTDIR\staging"
  IfFileExists "$INSTDIR\staging\*.*" fail
  ClearErrors
  SetOutPath "$INSTDIR\staging"
  FileOpen $0 "$INSTDIR\staging\.zvukopis" w
  FileWrite $0 "${VERSION}"
  FileClose $0
  IfErrors fail
  File /r "${PAYLOAD}\*.*"
  IfErrors fail
  SetOutPath "$INSTDIR"
  IfFileExists "$INSTDIR\staging\Zvukopis.exe" 0 fail
  IfFileExists "$INSTDIR\staging\Zvukopis.dll" 0 fail
  IfFileExists "$INSTDIR\staging\zvuk-worker.exe" 0 fail
  IfFileExists "$INSTDIR\staging\zvuk_ffi.dll" 0 fail
  IfFileExists "$INSTDIR\staging\ffmpeg.exe" 0 fail
  IfFileExists "$INSTDIR\staging\ffprobe.exe" 0 fail
  IfFileExists "$INSTDIR\staging\coreclr.dll" 0 fail
  !insertmacro CheckRunning
  IfFileExists "$INSTDIR\app\*.*" 0 activate
  IfFileExists "$INSTDIR\app\.zvukopis" 0 fail
  IfFileExists "$INSTDIR\previous\*.*" 0 +3
    IfFileExists "$INSTDIR\previous\.zvukopis" 0 fail
    RMDir /r "$INSTDIR\previous"
  IfFileExists "$INSTDIR\previous\*.*" fail
  ClearErrors
  Rename "$INSTDIR\app" "$INSTDIR\previous"
  IfErrors fail
  activate:
  ClearErrors
  Rename "$INSTDIR\staging" "$INSTDIR\app"
  IfErrors rollback
  StrCmp $Restart 1 0 register
  Call ProbeLaunch
  Pop $0
  StrCmp $0 1 register
  ; The candidate failed to start or exited before its UI was ready. The
  ; existing uninstaller, shortcut and registration are still untouched.
  !insertmacro CheckRunning
  ClearErrors
  Rename "$INSTDIR\app" "$INSTDIR\staging"
  IfErrors keepBoth rollback
  keepBoth:
    ; Never attempt to restart a failed candidate as the previous version.
    StrCpy $Restart 0
    Goto fail
  register:
  StrCpy $Restart 0
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortCut "$SMPROGRAMS\Звукопись.lnk" "$INSTDIR\app\Zvukopis.exe"
  WriteRegStr HKCU "${REGKEY}" "DisplayName" "Звукопись"
  WriteRegStr HKCU "${REGKEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${REGKEY}" "DisplayIcon" "$INSTDIR\app\Zvukopis.exe"
  WriteRegStr HKCU "${REGKEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${REGKEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegDWORD HKCU "${REGKEY}" "NoModify" 1
  WriteRegDWORD HKCU "${REGKEY}" "NoRepair" 1
  Goto done
  rollback:
    Rename "$INSTDIR\previous" "$INSTDIR\app"
  fail:
    Call RestartPrevious
    MessageBox MB_ICONSTOP|MB_OK "$(failed)" /SD IDOK
    SetErrorLevel 1
    Abort
  done:
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  SetRegView 64
  !insertmacro CheckRunning
  StrCpy $INSTDIR "$LOCALAPPDATA\Programs\Zvukopis"
  IfFileExists "$INSTDIR\app\.zvukopis" 0 +2
    RMDir /r "$INSTDIR\app"
  IfFileExists "$INSTDIR\previous\.zvukopis" 0 +2
    RMDir /r "$INSTDIR\previous"
  IfFileExists "$INSTDIR\staging\.zvukopis" 0 +2
    RMDir /r "$INSTDIR\staging"
  Delete "$SMPROGRAMS\Звукопись.lnk"
  DeleteRegKey HKCU "${REGKEY}"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd

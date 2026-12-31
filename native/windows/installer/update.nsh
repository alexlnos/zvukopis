!include "FileFunc.nsh"

; A normal installation has no handoff. For an in-app update, only the process
; which requested this particular install can release both of the wait gates.
Var ParentPID
Var Restart

!macro SerializeSetup
  System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\ru.zvukopis.windows.installing") p.r0 ?e'
  Pop $1
  ${If} $0 == 0
  ${OrIf} $1 == 183
    SetErrorLevel 1
    Abort
  ${EndIf}
  ; The kernel releases this handle on process exit.
!macroend

Function AwaitExit
  ${GetParameters} $0
  ClearErrors
  ${GetOptions} $0 "/ZVUPDATE=" $ParentPID
  IfErrors manual
  IfSilent +2
    Goto reject
  ; Limit the event names and process lookup to one canonical nonzero PID.
  IntFmt $0 "%u" "$ParentPID"
  StrCmp "$ParentPID" "$0" 0 reject
  StrCmp "$0" "0" reject
  IfFileExists "$INSTDIR\app\.zvukopis" 0 reject
  IfFileExists "$INSTDIR\app\Zvukopis.exe" 0 reject
  System::Call 'kernel32::OpenProcess(i 0x100000, i 0, i $ParentPID) p.r1'
  StrCmp $1 0 reject
  System::Call 'kernel32::OpenEventW(i 2, i 0, w "Local\ru.zvukopis.windows.setup.$ParentPID") p.r2'
  StrCmp $2 0 reject
  System::Call 'kernel32::OpenEventW(i 0x100000, i 0, w "Local\ru.zvukopis.windows.commit.$ParentPID") p.r3'
  StrCmp $3 0 reject
  System::Call 'kernel32::SetEvent(p r2)'
  System::Call 'kernel32::WaitForSingleObject(p r3, i 60000) i.r4'
  StrCmp $4 0 0 reject
  System::Call 'kernel32::WaitForSingleObject(p r1, i 60000) i.r4'
  StrCmp $4 0 0 reject
  System::Call 'kernel32::CloseHandle(p r1)'
  System::Call 'kernel32::CloseHandle(p r2)'
  System::Call 'kernel32::CloseHandle(p r3)'
  StrCpy $Restart 1
  Return
  manual:
    StrCpy $ParentPID ""
    ClearErrors
    Return
  reject:
    SetErrorLevel 1
    Abort
FunctionEnd

; Wait for either the new WinUI application's readiness event or its process
; exit. A slow boot is never a reason to kill a running application or move
; its binaries. Both waits are kernel waits, with no polling of the desktop.
Function ProbeLaunch
  StrCpy $6 0
  System::Call 'kernel32::GetCurrentProcessId() i.r8'
  System::Call 'kernel32::CreateEventW(p 0, i 1, i 0, w "Local\ru.zvukopis.windows.launch.$8") p.r7 ?e'
  Pop $9
  StrCmp $7 0 done
  StrCmp $9 183 closeEvent
  ; Allocate zero-initialized STARTUPINFOW and PROCESS_INFORMATION structures.
  ; Standard NSIS builds run the installer as a 32-bit process on x64 Windows.
  !if ${NSIS_PTR_SIZE} == 8
    !define ZV_STARTUPINFO_SIZE 104
  !else
    !define ZV_STARTUPINFO_SIZE 68
  !endif
  System::Call 'kernel32::GlobalAlloc(i 0x40, p ${ZV_STARTUPINFO_SIZE}) p.r0'
  StrCmp $0 0 closeEvent
  System::Call '*$0(i ${ZV_STARTUPINFO_SIZE})'
  System::Call 'kernel32::GlobalAlloc(i 0x40, p 24) p.r1'
  StrCmp $1 0 freeStartup
  StrCpy $9 '"$INSTDIR\app\Zvukopis.exe" --zv-update=$8'
  System::Call 'kernel32::CreateProcessW(w "$INSTDIR\app\Zvukopis.exe", w r9, p 0, p 0, i 0, i 0, p 0, w "$INSTDIR", p r0, p r1) i.r2'
  StrCmp $2 0 freeProcess
  System::Call '*$1(p .r3, p .r4)'
  System::Call 'kernel32::CloseHandle(p r4)'
  System::Call '*$1(p r7, p r3)'
  System::Call 'kernel32::WaitForMultipleObjects(i 2, p r1, i 0, i -1) i.r2'
  ${If} $2 == 0
    StrCpy $6 1
  ${ElseIf} $2 != 1
    ; A wait error must never let us rename a running program.
    System::Call 'kernel32::WaitForSingleObject(p r3, i -1)'
  ${EndIf}
  System::Call 'kernel32::CloseHandle(p r3)'
  freeProcess:
    System::Call 'kernel32::GlobalFree(p r1)'
  freeStartup:
    System::Call 'kernel32::GlobalFree(p r0)'
  closeEvent:
    System::Call 'kernel32::CloseHandle(p r7)'
  done:
    Push $6
FunctionEnd

; Also invoked for an extraction error before Section reaches its fail label.
; Only a build with our marker may be restored or relaunched.
Function RestartPrevious
  StrCmp $Restart 1 0 done
  StrCpy $Restart 0
  SetOutPath "$INSTDIR"
  IfFileExists "$INSTDIR\app\*.*" launch
  IfFileExists "$INSTDIR\previous\.zvukopis" 0 done
  Rename "$INSTDIR\previous" "$INSTDIR\app"
  launch:
    IfFileExists "$INSTDIR\app\.zvukopis" 0 done
    System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\ru.zvukopis.windows.running") p.r0'
    StrCmp $0 0 +2
      Goto done
    Exec '"$INSTDIR\app\Zvukopis.exe" --zv-rollback'
  done:
FunctionEnd

Function .onInstFailed
  Call RestartPrevious
FunctionEnd

Function un.onInit
  !insertmacro SerializeSetup
FunctionEnd

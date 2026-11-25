; LedgeSetup.nsi — per-user, no-UAC one-click installer for the single-process
; Ledge Windows bundle (Ledge.exe WinUI host + LedgeNative.dll runtime;
; LedgeNative.exe is retained only as a legacy maintenance helper + WinSparkle.dll update engine).
;
; Built by Windows/tools/Build-WindowsInstaller.ps1, which passes:
;   /DVERSION=<e.g. 0.1.0>
;   /DARCH=<x64|ARM64>
;   /DSTAGE=<directory containing the full bundle>
;
; It installs to $LOCALAPPDATA\Programs\Ledge (per-user, no admin prompt), keeps
; the user configuration in %LOCALAPPDATA%\Ledge untouched across upgrades, and
; supports silent upgrades with /S (used by WinSparkle): the resident is asked
; to complete bounded maintenance before files are replaced and Ledge relaunched.

!include "MUI2.nsh"
!include "LogicLib.nsh"

!define APP_NAME        "Ledge"
!define APP_PUBLISHER   "Ledge"
!define APP_EXE         "Ledge.exe"
!define APP_NATIVE_DLL  "LedgeNative.dll"
!define APP_MAINTENANCE "LedgeNative.exe"
!define APP_UNINST_KEY  "Software\Microsoft\Windows\CurrentVersion\Uninstall\Ledge"

; These are defined at makensis time via /D. Provide safe defaults so the script
; can at least be syntax-checked without args.
!ifndef VERSION
  !define VERSION "0.1.0"
!endif
!ifndef ARCH
  !define ARCH "x64"
!endif
!ifndef STAGE
  !define STAGE "."
!endif
; Absolute path is injected by Build-WindowsInstaller.ps1 so the installer lands
; exactly where the workflow expects, independent of makensis' working directory.
!ifndef SETUP_OUTFILE
  !define SETUP_OUTFILE "LedgeSetup-${VERSION}-${ARCH}.exe"
!endif

; Installer and uninstaller windows use the product mark. makensis resolves a
; resource path against the file system it is running on, so this stays a
; slash-separated path relative to this script (expanded here, at !define time -
; inside a later macro it would name the MUI include's directory instead). The
; release orchestrator additionally passes the absolute path via
; /DLEDGE_ICON=<path>, which is what actually pins the Windows build.
!define LEDGE_SCRIPT_DIR "${__FILEDIR__}\"
!ifndef LEDGE_ICON
  !define LEDGE_ICON "${LEDGE_SCRIPT_DIR}/../Assets/Ledge.ico"
!endif
!define MUI_ICON   "${LEDGE_ICON}"
!define MUI_UNICON "${LEDGE_ICON}"

Name "${APP_NAME} ${VERSION}"
OutFile "${SETUP_OUTFILE}"
InstallDir "$LOCALAPPDATA\Programs\${APP_NAME}"
InstallDirRegKey HKCU "${APP_UNINST_KEY}" "InstallLocation"
RequestExecutionLevel user
Unicode true
SetCompressor lzma

!define MUI_ABORTWARNING
; The install section launches the app itself. The finish page is skipped in
; silent (/S) upgrades, so it must not be the only place that relaunches, and
; marking it NORUN avoids a second launch after an interactive install.
!define MUI_FINISHPAGE_NORUN

!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

; The adapter may remain pinned in Explorer after Ledge exits. Probe before
; maintenance or any install-tree/shortcut/registry mutation. OPEN_EXISTING
; requests write access but performs no writes; missing files are safe.
!macro _CheckHookWritable
  Push $0
  Push $1
  Push $2
  StrCpy $2 1
  System::Call 'kernel32::CreateFileW(w "$INSTDIR\LedgeTaskbarHook.dll", i 0x40000000, i 7, p 0, i 3, i 0x80, p 0) p.r0 ?e'
  Pop $1
  ${If} $0 == -1
    ; Only ERROR_FILE_NOT_FOUND / ERROR_PATH_NOT_FOUND permit a fresh install.
    ${If} $1 != 2
    ${AndIf} $1 != 3
      StrCpy $2 0
    ${EndIf}
  ${Else}
    System::Call 'kernel32::CloseHandle(p r0) i.r2 ?e'
    Pop $1
  ${EndIf}
  ${If} $2 == 0
    SetErrorLevel 1
    DetailPrint "Ledge taskbar DLL is in use or cannot be opened safely (error $1). Sign out or reboot, then retry before launching Ledge. No installation changes were made."
    IfSilent +2
    MessageBox MB_OK|MB_ICONSTOP "Ledge 安装/卸载已停止：任务栏 DLL 正在使用或无法确认可写（错误码 $1）。尚未修改安装文件。请保存工作，注销 Windows 账户或自行重启，再在启动 Ledge 前重试；若仍失败，请检查文件权限。安装器不会重启 Explorer 或自动重启系统。"
    Pop $2
    Pop $1
    Pop $0
    Abort
  ${EndIf}
  Pop $2
  Pop $1
  Pop $0
!macroend

; Ask a freshly staged native helper to perform the bounded maintenance
; transaction. The helper scopes the resident check to $INSTDIR, rejects a
; resident from another checkout, and never uses taskkill/force termination.
!macro _RunMaintenance
  InitPluginsDir
  SetOutPath "$PLUGINSDIR\LedgeMaintenance"
  ; Preserve the application filename so the resident can recognize the
  ; freshly staged helper, while keeping it outside the target install tree.
  File /oname=LedgeNative.exe "${STAGE}\${APP_MAINTENANCE}"
  File /nonfatal /oname=WinSparkle.dll "${STAGE}\WinSparkle.dll"
  File /oname=Invoke-Maintenance.ps1 "${LEDGE_SCRIPT_DIR}Invoke-Maintenance.ps1"
  ClearErrors
  ExecWait '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$PLUGINSDIR\LedgeMaintenance\Invoke-Maintenance.ps1" -HelperPath "$PLUGINSDIR\LedgeMaintenance\LedgeNative.exe" -InstallRoot "$INSTDIR"' $0
  ${If} ${Errors}
    StrCpy $0 "25"
  ${EndIf}
  ${If} $0 != "0"
    SetErrorLevel 1
    ${If} $0 == "22"
      StrCpy $1 "有窗口或救援记录未能安全恢复"
    ${ElseIf} $0 == "23"
      StrCpy $1 "维护助手无法确认 Ledge 已安全退出"
    ${ElseIf} $0 == "24"
      StrCpy $1 "等待 Ledge 退出超时"
    ${ElseIf} $0 == "25"
      StrCpy $1 "无法启动维护助手或 PowerShell"
    ${Else}
      StrCpy $1 "维护阶段返回未知错误"
    ${EndIf}
    IfSilent +2
    MessageBox MB_OK|MB_ICONSTOP "Ledge 更新已停止：$1。请先关闭设置窗口并从托盘菜单正常退出，然后重试。未完成的救援记录会保留；请勿强制结束进程。错误码: $0"
    Abort
  ${EndIf}
!macroend

Section "Ledge"
  !insertmacro _CheckHookWritable
  SetShellVarContext current

  ; Detect fresh install vs upgrade: on a fresh install there is no app exe yet,
  ; so we can create a Desktop shortcut without re-adding it on every update.
  IfFileExists "$INSTDIR\${APP_EXE}" upgrade 0
  IfFileExists "$INSTDIR\${APP_MAINTENANCE}" upgrade freshInstall
freshInstall:
  CreateDirectory "$DESKTOP"
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}"
  Goto filesInstalled
upgrade:
  ; upgrade: leave the user's Desktop shortcuts as the user arranged them
  ; and restore/exit only the resident belonging to this $INSTDIR. The helper itself is legacy maintenance-only.
  !insertmacro _RunMaintenance
  ; Retarget an existing product shortcut from the legacy resident, but do not
  ; recreate one the user removed.
  IfFileExists "$DESKTOP\${APP_NAME}.lnk" 0 filesInstalled
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}"
filesInstalled:

  SetOutPath "$INSTDIR"
  File /r "${STAGE}\*.*"

  ; Start Menu shortcut.
  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}"

  ; Uninstaller + registry, so Settings -> Apps shows Ledge.
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKCU "${APP_UNINST_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "${APP_UNINST_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${APP_UNINST_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKCU "${APP_UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${APP_UNINST_KEY}" "DisplayIcon" "$INSTDIR\${APP_EXE}"
  WriteRegStr HKCU "${APP_UNINST_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "${APP_UNINST_KEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKCU "${APP_UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${APP_UNINST_KEY}" "NoRepair" 1
  WriteRegDWORD HKCU "${APP_UNINST_KEY}" "EstimatedSize" 90000

  ; Launch the tray app. This is the only relaunch path for silent (/S)
  ; upgrades, where WinSparkle suppresses all installer UI including the
  ; finish page.
  Exec '"$INSTDIR\${APP_EXE}"'
SectionEnd

Section "Uninstall"
  !insertmacro _CheckHookWritable
  SetShellVarContext current

  !insertmacro _RunMaintenance

  Delete "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk"
  RMDir "$SMPROGRAMS\${APP_NAME}"
  Delete "$DESKTOP\${APP_NAME}.lnk"

  Delete "$INSTDIR\Uninstall.exe"
  RMDir /r "$INSTDIR"

  DeleteRegKey HKCU "${APP_UNINST_KEY}"
  ; The Ledge host owns this value; without removing it, Windows keeps
  ; trying to start a deleted exe at every sign-in and a dead "Ledge" row stays
  ; in Task Manager → Startup. WinSparkle's own state under HKCU\Software\Ledge
  ; is left alone on purpose: it carries the user's update consent and skipped
  ; versions, which a reinstall should inherit.
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "${APP_NAME}"
  ; User configuration lives in %LOCALAPPDATA%\Ledge, outside the install
  ; directory, and is deliberately retained on uninstall.
SectionEnd

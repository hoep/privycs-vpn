Unicode true

####
## Please note: Template replacements don't work in this file. They are provided with default defines like
## mentioned underneath.
## If the keyword is not defined, "wails_tools.nsh" will populate them with the values from ProjectInfo.
## If they are defined here, "wails_tools.nsh" will not touch them. This allows to use this project.nsi manually
## from outside of Wails for debugging and development of the installer.
##
## For development first make a wails nsis build to populate the "wails_tools.nsh":
## > wails build --target windows/amd64 --nsis
## Then you can call makensis on this file with specifying the path to your binary:
## For a AMD64 only installer:
## > makensis -DARG_WAILS_AMD64_BINARY=..\..\bin\app.exe
## For a ARM64 only installer:
## > makensis -DARG_WAILS_ARM64_BINARY=..\..\bin\app.exe
## For a installer with both architectures:
## > makensis -DARG_WAILS_AMD64_BINARY=..\..\bin\app-amd64.exe -DARG_WAILS_ARM64_BINARY=..\..\bin\app-arm64.exe
####
## The following information is taken from the ProjectInfo file, but they can be overwritten here.
####
## !define INFO_PROJECTNAME    "MyProject" # Default "{{.Name}}"
## !define INFO_COMPANYNAME    "MyCompany" # Default "{{.Info.CompanyName}}"
## !define INFO_PRODUCTNAME    "MyProduct" # Default "{{.Info.ProductName}}"
## !define INFO_PRODUCTVERSION "1.0.0"     # Default "{{.Info.ProductVersion}}"
## !define INFO_COPYRIGHT      "Copyright" # Default "{{.Info.Copyright}}"
###
## !define PRODUCT_EXECUTABLE  "Application.exe"      # Default "${INFO_PROJECTNAME}.exe"
## !define UNINST_KEY_NAME     "UninstKeyInRegistry"  # Default "${INFO_COMPANYNAME}${INFO_PRODUCTNAME}"
####
## !define REQUEST_EXECUTION_LEVEL "admin"            # Default "admin"  see also https://nsis.sourceforge.io/Docs/Chapter4.html
####
## Include the wails tools
####
!include "wails_tools.nsh"

# The version information for this two must consist of 4 parts
VIProductVersion "${INFO_PRODUCTVERSION}.0"
VIFileVersion    "${INFO_PRODUCTVERSION}.0"

VIAddVersionKey "CompanyName"     "${INFO_COMPANYNAME}"
VIAddVersionKey "FileDescription" "${INFO_PRODUCTNAME} Installer"
VIAddVersionKey "ProductVersion"  "${INFO_PRODUCTVERSION}"
VIAddVersionKey "FileVersion"     "${INFO_PRODUCTVERSION}"
VIAddVersionKey "LegalCopyright"  "${INFO_COPYRIGHT}"
VIAddVersionKey "ProductName"     "${INFO_PRODUCTNAME}"

# Enable HiDPI support. https://nsis.sourceforge.io/Reference/ManifestDPIAware
ManifestDPIAware true

!include "MUI.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"

# Process ID of the app that started this setup as an update (/UPDATE=<pid>),
# empty when a person started it.
Var UpdatePid

!define MUI_ICON "..\icon.ico"
!define MUI_UNICON "..\icon.ico"
# !define MUI_WELCOMEFINISHPAGE_BITMAP "resources\leftimage.bmp" #Include this to add a bitmap on the left side of the Welcome Page. Must be a size of 164x314
!define MUI_FINISHPAGE_NOAUTOCLOSE # Wait on the INSTFILES page so the user can take a look into the details of the installation steps
!define MUI_ABORTWARNING # This will warn the user if they exit from the installer.

!insertmacro MUI_PAGE_WELCOME # Welcome to the installer page.
# !insertmacro MUI_PAGE_LICENSE "resources\eula.txt" # Adds a EULA page to the installer
!insertmacro MUI_PAGE_DIRECTORY # In which folder install page.
!insertmacro MUI_PAGE_INSTFILES # Installing page.
!insertmacro MUI_PAGE_FINISH # Finished installation page.

!insertmacro MUI_UNPAGE_INSTFILES # Uinstalling page

!insertmacro MUI_LANGUAGE "English" # Set the Language of the installer

## The following two statements can be used to sign the installer and the uninstaller. The path to the binaries are provided in %1
#!uninstfinalize 'signtool --file "%1"'
#!finalize 'signtool --file "%1"'
# Set by desktop/scripts/sign-and-publish-windows.ps1. The uninstaller only
# exists inside the setup, so it has to be signed while that is being packed.
!ifdef SIGN_COMMAND
    !uninstfinalize '${SIGN_COMMAND} "%1"' = 0
!endif

Name "${INFO_PRODUCTNAME}"
OutFile "..\..\bin\${INFO_PROJECTNAME}-${ARCH}-installer.exe" # Name of the installer's file.
InstallDir "$PROGRAMFILES64\${INFO_COMPANYNAME}\${INFO_PRODUCTNAME}" # Default installing folder ($PROGRAMFILES is Program Files folder).
ShowInstDetails show # This will always show the installation details.

Function .onInit
   !insertmacro wails.checkArchitecture
   ${GetParameters} $0
   ClearErrors
   ${GetOptions} $0 "/UPDATE=" $UpdatePid
   ${If} ${Errors}
      StrCpy $UpdatePid ""
   ${EndIf}
FunctionEnd

# The app and the helper service are the same .exe, and Windows does not
# replace a file that is in use. So both have to end before files are copied.
Function stopRunningApp
    ${If} $UpdatePid != ""
        # The app disconnects the VPN and releases the kill switch while it
        # closes, and needs the helper for that. Wait for it, 60 seconds at most.
        System::Call 'kernel32::OpenProcess(i 0x00100000, i 0, i $UpdatePid) p .r0'
        ${If} $0 P<> 0
            System::Call 'kernel32::WaitForSingleObject(p r0, i 60000) i .r1'
            System::Call 'kernel32::CloseHandle(p r0)'
        ${EndIf}
    ${Else}
        ${Do}
            # Class and title: an Explorer window may have the same title.
            FindWindow $0 "wailsWindow" "${INFO_PRODUCTNAME}"
            ${If} $0 == 0
                ${Break}
            ${EndIf}
            MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "${INFO_PRODUCTNAME} is running. Please quit it from its tray icon, then choose Retry." /SD IDCANCEL IDRETRY again
            Abort "Cancelled: ${INFO_PRODUCTNAME} is still running."
            again:
        ${Loop}
    ${EndIf}
    # "net stop" waits until the service has ended, "sc stop" does not.
    nsExec::Exec 'net.exe stop PrivycsVPNHelper /y'
    Pop $0
    # Tunnel services left behind run the same .exe.
    nsExec::Exec 'taskkill.exe /F /IM "${PRODUCT_EXECUTABLE}"'
    Pop $0
    Sleep 500
FunctionEnd

Section
    !insertmacro wails.setShellContext

    !insertmacro wails.webview2runtime

    Call stopRunningApp

    SetOutPath $INSTDIR

    !insertmacro wails.files

    # Wintun TUN driver — required for AmneziaWG (and any future
    # in-process wireguard-go path) on Windows. amneziawg-go's
    # tun package LoadLibraries wintun.dll at runtime; without
    # it the helper-side AWG backend fails immediately at
    # CreateAdapter. CI's "Fetch wintun.dll" step stages the
    # signed amd64 build from wintun.net into build/bin/ before
    # `wails build -nsis` runs, so this File directive picks it
    # up at compile time and ships it next to the .exe.
    File "..\..\bin\wintun.dll"

    CreateShortcut "$SMPROGRAMS\${INFO_PRODUCTNAME}.lnk" "$INSTDIR\${PRODUCT_EXECUTABLE}"
    CreateShortCut "$DESKTOP\${INFO_PRODUCTNAME}.lnk" "$INSTDIR\${PRODUCT_EXECUTABLE}"

    !insertmacro wails.associateFiles
    !insertmacro wails.associateCustomProtocols

    # Install PrivycsVPNHelper as an auto-start Windows service running as
    # LocalSystem. The service hosts the privileged helper (invoked with the
    # --helper flag on the same binary) and exposes the IPC socket under
    # %PROGRAMDATA%\PrivycsVPN\helper.sock. With this in place, all VPN
    # connect/disconnect operations run without UAC prompts.
    DetailPrint "Installing PrivycsVPNHelper service..."
    # Silent stop+delete of any previous install. 2>&1 suppresses the
    # "service does not exist" (1060) noise on fresh installs.
    nsExec::Exec 'cmd.exe /C sc.exe stop PrivycsVPNHelper > nul 2>&1'
    nsExec::Exec 'cmd.exe /C sc.exe delete PrivycsVPNHelper > nul 2>&1'
    nsExec::ExecToLog 'sc.exe create PrivycsVPNHelper binPath= "\"$INSTDIR\${PRODUCT_EXECUTABLE}\" --helper" start= auto DisplayName= "Privycs VPN Helper" obj= LocalSystem'
    nsExec::ExecToLog 'sc.exe description PrivycsVPNHelper "Runs privileged VPN operations on behalf of the Privycs VPN desktop client so users do not get UAC prompts on every connect."'
    # SCM auto-restart DISABLED: prior config (restart 3x within 60s) turned
    # any single helper crash into a respawn storm — partial WFP filter state
    # from one crash overlapped with the next attempt's setup, eating handles
    # in npfs.sys / wf.dll, correlated with system instability and BSOD on
    # user test machines. If the helper crashes now it stays stopped; the
    # main app surfaces this via GetHelperStatus() so the user can manually
    # restart from a clean state, or reinstall, rather than the OS amplifying
    # one bug into a kernel-pressure cascade.
    nsExec::ExecToLog 'sc.exe failure PrivycsVPNHelper reset= 0 actions= ""'
    nsExec::ExecToLog 'sc.exe start PrivycsVPNHelper'

    !insertmacro wails.writeUninstaller

    # Updated from inside the app: open it again. Through the Explorer, so it
    # runs as the user and not with the administrator rights of this setup.
    ${If} $UpdatePid != ""
        Exec '"$WINDIR\explorer.exe" "$INSTDIR\${PRODUCT_EXECUTABLE}"'
    ${EndIf}
SectionEnd

Section "uninstall"
    !insertmacro wails.setShellContext

    # Remove the PrivycsVPNHelper service before deleting the binary.
    # Silent: avoid "service does not exist" noise if already gone.
    # "net stop" waits until the service has ended and its files are free.
    nsExec::Exec 'net.exe stop PrivycsVPNHelper /y'
    nsExec::Exec 'cmd.exe /C sc.exe delete PrivycsVPNHelper > nul 2>&1'

    # Remove helper-managed data (tunnel configs, logs, socket).
    # $APPDATA is %PROGRAMDATA% here: wails.setShellContext chose "all users".
    RMDir /r "$APPDATA\PrivycsVPN"

    RMDir /r "$AppData\${PRODUCT_EXECUTABLE}" # Remove the WebView2 DataPath

    RMDir /r $INSTDIR

    Delete "$SMPROGRAMS\${INFO_PRODUCTNAME}.lnk"
    Delete "$DESKTOP\${INFO_PRODUCTNAME}.lnk"

    !insertmacro wails.unassociateFiles
    !insertmacro wails.unassociateCustomProtocols

    !insertmacro wails.deleteUninstaller
SectionEnd

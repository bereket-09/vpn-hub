; VPN Hub installer hooks: the installer already runs as administrator, so it registers
; VPN Hub's background helper here. The helper is the same vpn-hub.exe started with
; --helper-service; it runs the few things that need admin rights (OpenConnect,
; WireGuard tunnel services) so the app itself never has to be run as administrator.

!macro NSIS_HOOK_PREINSTALL
  nsExec::Exec 'sc.exe stop VPNHubHelper'
  Sleep 1500
!macroend

!macro NSIS_HOOK_POSTINSTALL
  nsExec::Exec 'sc.exe delete VPNHubHelper'
  Sleep 500
  nsExec::Exec 'sc.exe create VPNHubHelper binPath= "\"$INSTDIR\vpn-hub.exe\" --helper-service" start= auto DisplayName= "VPN Hub Helper"'
  nsExec::Exec 'sc.exe description VPNHubHelper "Starts and stops VPN connections that need administrator rights for VPN Hub."'
  nsExec::Exec 'sc.exe failure VPNHubHelper reset= 60 actions= restart/2000/restart/5000/none/0'
  nsExec::Exec 'sc.exe start VPNHubHelper'
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  nsExec::Exec 'sc.exe stop VPNHubHelper'
  Sleep 1500
  nsExec::Exec 'sc.exe delete VPNHubHelper'
!macroend

!macro NSIS_HOOK_POSTUNINSTALL
!macroend

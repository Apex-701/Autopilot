I have developed a few different scripts to help streamline the process of adding computers to Intune Autopilot and getting them enrolled.  The mnain issue has been automating the process of both adding them to autopilot and also enrolling them during OOBE.  Microsoft does not support those steps natively so my script gets around that by adding an OOBE reset once the autopilot add portion has been completed and verified.  This works on previously used PCs as well as brand new OEM machines.

"UploadAutopilotHash-AND-REBOOT-TO-OOBE-TEMPLATE.ps1" is mainly intended for brand new out of the box PCs that need to get their hash uploaded (or for PCs that need to get added and are ready to be reset to OOBE status), but can also be used on previously used machines as long as you are ok with keeping their installed apps installed. 

Pre-req's for these scripts:
  - Autopilot device profile has been set up in Intune, ideally in "self-driven" mode.
  - Dynmic group create with this context: "(device.devicePhysicalIds -any (_ -contains "[ZTDId]"))"
  - Enterprise app in Azure has been created, usually named something like "Autopilot hash upload".
  - Graph application permissions for DeviceManagemetnServiceConfig.ReadWrite.All have been added to the application and admin has granted request.
  - Secret key has been created for app.
  - Copy and paste the tenant id, client id (app id), and key value you have stored somewhere into the script as noted near the top.
  - 
If deploying a brand new PC, ideally it's best to pacakge it into a ppkg file via Windows Configuration designer, and put the ppkg on the root of a USB stick which has been formatted with FAT32.
Plug the USB stick into the PC, power it on, connect it to internet, and the script will take over and after it has been added to autopilot it will do an OOBE reset and reboot.
After the reset and reboot, OOBE should automatically see that the PC is tied to autopilot and begin Intune enrollment.  A windows login screen should be ready within a few minutes, ready for an Intune licensed user to log in.


For simply adding a PC to autopilot without rebooting to OOBE, please use the UploadAutopilotHash-TEMPLATE.ps1 script which will not reboot the PC, it ONLY adds the device's hash to the tenant's autopilot devices.

For adding a PC to autopilot WITH an option Group Tag, please use the AutopilotHashUpload-WITHGROUPTAG-TEMPLATE.ps1.  This will tag the device with a name or ID which can be handy if you also create a dynamic group that will look for that group tag, add it to the group automatically, and then you can assign that group to special apps/configs/etc.

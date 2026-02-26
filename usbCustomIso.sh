# Define OneView appliance connection details
#

#import variables from varibles file
. .\variables.ps1

#If using self signed certs then need the following
#add-type @"
#    using System.Net;
#    using System.Security.Cryptography.X509Certificates;
#    public class TrustAllCertsPolicy : ICertificatePolicy {
#        public bool CheckValidationResult(
#            ServicePoint srvPoint, X509Certificate certificate,
#            WebRequest request, int certificateProblem) {
#            return true;
#        }
#    }
#"@
#[System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy
# Load Required Powershell Modules
if (-not (get-module HPEOneview.850)) {
	Import-Module HPEOneView.850
}

Import-Module HPEiLOCmdlets

# Connect to OV
$secpasswd = ConvertTo-SecureString $OVPassword -AsPlainText -Force
$OVCreds = New-Object System.Management.Automation.PSCredential ("$OVUsername", $secpasswd)
$MyConnection = Connect-OVMgmt -hostname $OVname -Credential $OVCreds -AuthLoginDomain $OVDomain

# Read CSV file import servers to provision
$csvData = Import-Csv -Path $csvFilePath
#$row = $csvData[0]
# Iterate through each row in the CSV

function ProfileProvisioning {

	foreach ($row in $csvData) {
		$OVservername = $row.OVservername
		$hostname = $row.hostname
		$profileName = $hostname
		$serverhardware = get-OVserver -Name $OVservername
		$iloIP = $serverhardware.mpHostInfo.mpIpAddresses[0].address
				
		try {
			$connection = Connect-HPEiLO $iloIP -Username $ilouser -Password $ilopass -DisableCertificateAuthentication
		}
		catch {
			Write-Error "Failed to connect to iLO at IP address $iloIP $_"
			exit
		}



		if ( !$serverhardware.serverProfileUri ) {
			try {
				$connection | Set-HPEiLOServerPower -Power PressAndHold
				write-host "trying to poweroff server $hostname"
				Start-sleep 20
				$status = $connection | Get-HPEiLOServerPower
				$powerStatus = $status.Power
				write-host "Host power status = $powerStatus"
				while ($powerStatus -ne "Off") {
					$status = $connection | Get-HPEiLOServerPower
					$powerStatus = $status.Power
					write-host "sleeping 5 seconds wait for server$iloIP to power on = $powerStatus"
					Start-Start-Sleep 5
				}
			}
			catch {
				Write-Error "Failed to power off server $iloIP $_"
				exit
			}
			$spt = Get-OVServerProfileTemplate -Name $OVtemplatename 
			write-host " applying profile to serverhardware $hostname"
			New-OVServerProfile -name $profileName -Server $serverhardware -ServerProfileTemplate $OVtemplatename | Wait-OVTaskComplete
			Start-Sleep 180
		}
 }
	
}

ProfileProvisioning

function DeplyOs {
	foreach ($row in $csvData) {
		$OVservername = $row.OVservername
		$hostip = $row.hostip
		$domainame = $row.domainame
		$hostname = $row.hostname
		$gateway = $row.gateway
		$serverhardware = get-OVserver -Name $OVservername
		$iloIP = $serverhardware.mpHostInfo.mpIpAddresses[0].address

		try {
			$connection = Connect-HPEiLO $iloIP -Username $ilouser -Password $ilopass -DisableCertificateAuthentication
		}
		catch {
			Write-Error "Failed to connect to iLO at IP address $iloIP $_"
			exit
		}


		# Start server and do refresh of OneView server object to get mac addresses
		get-OVserver -Name $OVservername | start-OVserver | Wait-OVTaskComplete
		#write-host "going to sleep for 3 minutes waiting for power on"

		write-host "found OneView Server Hardware $hostname"
		$mac1 = $null
		$mac2 = $null
		$loop = 5
		While ( $loop -ne 0 ) {
			foreach ( $device in $serverhardware.portMap.deviceSlots) {
				if ($device.location -eq "Ocp" -and $device.slotNumber -eq $ocpSlot ) {
					$mac1 = $device.physicalPorts[0].mac
					$mac2 = $device.physicalPorts[1].mac
				}
			}
			if ( !$mac1 -and !$mac2) {
				write-host " refesh server waiting for mac info from OneView $hostname"
				Update-OVServer -InputObject $serverhardware | Wait-OVTaskComplete
				$serverhardware = get-OVserver -Name $OVservername
			}
			$loop = $loop - 1
		}
		if (!$mac1 ) {
			write-host "no mac address found for first nic on OCP slot $(ocpSlot): Skipping provision of $hostname"
			continue
		}
		#   create Kickstart template
		write-host "creating kickstart file for $hostname"
		$templateContent = Get-Content -Path $kstemplateFilePath
		# Replace placeholders with actual values
		$templateContent = $templateContent -replace "%hostip%", $hostip
		$templateContent = $templateContent -replace "%netmask%", $netmask
		$templateContent = $templateContent -replace "%gateway%", $gateway
		$templateContent = $templateContent -replace "%dns1%", $nameserver
		$templateContent = $templateContent -replace "%hostname%", $hostname
		$templateContent = $templateContent -replace "%domainame%", $domainame
		$templateContent = $templateContent -replace "%mac1%", $mac1
		$templateContent = $templateContent -replace "%mac2%", $mac2
		$templateContent | Out-File -FilePath $ksfile -Encoding ASCII

		#  copy copy kickstart file to Linux Webserver
		# Before copying the kickstart - run this command from powershell host - ssh-keygen -t rsa -C "your_email@youremail.com"
		# under your home directory of the logged in user edit the .ssh/id_rsa.pub and copy its contents
		# Log into your linux webserver and create a directory under your home dirctory mkdir ~/.ssh.  Chmod 700 ~./ssh 
		# create a file ~/.ssh/authorized_keys and paste the contents from the copy into this file.  Chmod 600 ~/.ssh/authorized_keys
		scp $ksfile  $scpuser"@"$scphost":"$putfiledir
		$ksfilename = Split-Path -Path $ksfile -Leaf
		$usbimage = ssh $scpuser"@"$scphost $putfiledir/ks_to_floppy.sh -k $putfiledir/$ksfilename -p $putfiledir
		if ($usbimage -notmatch '\.img$') {
			write-host " USB image create was not successful for host $hostname"
			continue
		}
		#   "Mounting $ISOpath to $iloIP"
		#	get The ILO IP from the $serverhardware
		#$iloIP = $serverhardware.mpHostInfo.mpIpAddresses[0].address
		#$connection = Connect-HPEiLO $iloIP -Username $ilouser -Password $ilopass -DisableCertificateAuthentication
		write-host "Working on server $hostname"
		write-host "Powering off server"
		#$serverhardware | stop-OVserver -Force | Wait-OVTaskComplete
		Start-Sleep -Seconds 10  # Wait for 10 seconds
		$connection | Set-HPEiLOServerPower -Power PressAndHold
		Start-Sleep -Seconds 10  # Wait for 10 seconds
		$status = $connection | Get-HPEiLOServerPower
		$powerStatus = $status.Power
		write-host "PowerStatus = $powerStatus"
		while ($powerStatus -ne "Off") {
			$status = $connection | Get-HPEiLOServerPower
			$powerStatus = $status.Power
			write-host "sleeping 5 seconds wait for server $hostname to power on = $powerStatus"
			Start-Sleep 5
		}
		Start-Sleep 20
		write-host "Set Boot from CD in ILO"
		#,$connection | set-hpeiloonetimebootoption -BootSourceOverrideEnable Continuous -BootSourceOverrideTarget CD
		$connection | set-hpeiloonetimebootoption -BootSourceOverrideEnable Continuous -BootSourceOverrideTarget CD
	
		# ,$connection | Mount-HPEiLOVirtualMedia -Device CD -ImageURL $Isopath
		# ,$connection | Mount-HPEiLOVirtualMedia -Device USBStick -ImageURL $usbpath$usbimage
		$connection | Mount-HPEiLOVirtualMedia -Device CD -ImageURL $Isopath
		$connection | Mount-HPEiLOVirtualMedia -Device USBStick -ImageURL $usbpath$usbimage
		# ,$connection | Set-HPEiLOServerPower -Power On
		write-host "about to power on $hostname"
		#$serverhardware | start-OVserver | Wait-OVTaskComplete
		$connection | Set-HPEiLOServerPower -Power On
		write-host "PowerStatus = $powerStatus"
		$status = $connection | Get-HPEiLOServerPower
		$powerStatus = $status.Power
		write-host "PowerStatus = $powerStatus"
		while ($powerStatus -ne "On") {
			$status = $connection | Get-HPEiLOServerPower
			$powerStatus = $status.Power
			write-host "sleeping 5 seconds wait for server power on server $hostname. PowerStatus = $powerStatus"
			Start-Sleep 5
			#,$connection | Set-HPEiLOServerPower -Power On
		}

		$timeout = 15 # Seconds to wait between checks
		$result = Test-Connection -ComputerName $hostip -Quiet
		# wait until server install and booted up 
		write-host "Waiting for OS to be installed and mgmt network to come up - $hostname"
		while (-not $result) {
			$result = Test-Connection -ComputerName $hostip -Quiet
			Start-Sleep -Seconds $timeout
			#  $result = Test-Connection -ComputerName $hostip -Quiet
			# if ($result) {
			# 	write-host "Server Network is UP"
			# 	write-host "Will break loop"
			#    break # Exit the loop
			#    write-host "Loop broken"
			# } else {
			# 	Start-Sleep -Seconds $timeout
			# }
		}

		# clean up Kickstart and USB image file on webserver
		write-host "Will clean up image"
		ssh -t $scpuser"@"$scphost "sudo rm $putfiledir/$usbimage"
		ssh -t $scpuser"@"$scphost "sudo rm $putfiledir/$ksfilename"
		write-host "done cleaning up image"
	
		# close connections
		# ,$connection | set-hpeiloonetimebootoption -BootSourceOverrideEnable Disabled 
		# ,$connection | Dismount-HPEiLOVirtualMedia -Device CDROM
		# ,$connection | Dismount-HPEiLOVirtualMedia -Device USBStick
		$connection | set-hpeiloonetimebootoption -BootSourceOverrideEnable Disabled 
		$connection | Dismount-HPEiLOVirtualMedia -Device CD
		$connection | Dismount-HPEiLOVirtualMedia -Device USBStick
		write-host "log out of $hostname"
		Disconnect-HPEiLO -Connection $connection
	}
}
DeplyOs


$MyConnection | Disconnect-OVMgmt
write-host "Script Completed"
ed to create image"
        exit -1
    fi

    isohybrid --uefi ${REMOTE_HTTP_PATH}/${custom_iso_file}

    cd ${START}

    # Cleanup the working directory
    rm -rf ${TEMP_WORK_DIR}
    echo "Customized ${LINUX_LABEL} ISO is located at : ${REMOTE_HTTP_PATH}/${custom_iso_file}"
fi


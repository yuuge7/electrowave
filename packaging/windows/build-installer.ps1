$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$versionLine = Get-Content -LiteralPath (Join-Path $repo 'pubspec.yaml') | Where-Object { $_ -match '^version:' } | Select-Object -First 1
$appVersion = ($versionLine -replace '^version:\s*', '') -replace '\+.*$', ''
if ($appVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid pubspec version' }
$bundle = Join-Path $repo 'build/windows/x64/runner/Release'
if (!(Test-Path -LiteralPath (Join-Path $bundle 'electrowave.exe'))) { throw 'Run flutter build windows --release first' }
# App-local Visual C++ runtime, as required by Flutter's Windows deployment
# guide, so installation works on machines without Visual Studio.
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
if (Test-Path -LiteralPath $vswhere) {
    $visualStudio = & $vswhere -latest -products '*' -property installationPath
    $redist = Join-Path $visualStudio 'VC/Redist/MSVC'
    foreach ($name in @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')) {
        $runtime = Get-ChildItem -LiteralPath $redist -Recurse -Filter $name | Where-Object { $_.FullName -match '\\x64\\Microsoft.VC\d+\.CRT\\' } | Sort-Object FullName -Descending | Select-Object -First 1
        if (!$runtime) { throw "Visual C++ runtime not found: $name" }
        Copy-Item -LiteralPath $runtime.FullName -Destination (Join-Path $bundle $name) -Force
    }
} else { throw 'Visual Studio runtime redistributables were not found' }
$toolFolder = Join-Path $repo 'build/tooling/wix4'
$compilerPath = Join-Path $toolFolder 'wix.exe'
if (!(Test-Path -LiteralPath $compilerPath)) {
    & dotnet tool install wix --version 4.0.6 --tool-path $toolFolder
    if ($LASTEXITCODE -ne 0) { throw 'Could not install the WiX compiler from NuGet' }
}
# WiX keeps extensions in a .wix folder below the current directory.
$uiExtension = Join-Path $toolFolder '.wix/extensions/WixToolset.UI.wixext/4.0.6/wixext4/WixToolset.UI.wixext.dll'
if (!(Test-Path -LiteralPath $uiExtension)) {
    Push-Location -LiteralPath $toolFolder
    try { & $compilerPath extension add WixToolset.UI.wixext/4.0.6 } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $uiExtension)) { throw 'Could not install the WiX dialogs from NuGet' }
}
$output = Join-Path $repo 'build/installer'
New-Item -ItemType Directory -Path $output -Force | Out-Null

# Setup artwork, drawn from the app logo at the sizes WiX dialogs expect.
Add-Type -AssemblyName System.Drawing
function Save-SetupImage([string] $path, [int] $width, [int] $height, [int] $panelWidth, [System.Drawing.Rectangle] $logoArea) {
    $logo = [System.Drawing.Image]::FromFile((Join-Path $repo 'web/music.png'))
    $image = [System.Drawing.Bitmap]::new($width, $height, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $canvas = [System.Drawing.Graphics]::FromImage($image)
    $panel = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(23, 23, 28))
    try {
        $canvas.Clear([System.Drawing.Color]::White)
        $canvas.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        if ($panelWidth -gt 0) { $canvas.FillRectangle($panel, 0, 0, $panelWidth, $height) }
        $canvas.DrawImage($logo, $logoArea)
        $image.Save($path, [System.Drawing.Imaging.ImageFormat]::Bmp)
    } finally { $panel.Dispose(); $canvas.Dispose(); $image.Dispose(); $logo.Dispose() }
}
$dialogImage = Join-Path $output 'setup-dialog.bmp'
$bannerImage = Join-Path $output 'setup-banner.bmp'
Save-SetupImage $dialogImage 493 312 164 ([System.Drawing.Rectangle]::new(34, 108, 96, 96))
Save-SetupImage $bannerImage 493 58 0 ([System.Drawing.Rectangle]::new(440, 9, 40, 40))

function Escape-Xml([string] $value) { return [System.Security.SecurityElement]::Escape($value) }
function Stable-Id([string] $value) {
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try { return 'E' + ([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($value)))).Replace('-', '').Substring(0, 40) }
    finally { $hash.Dispose() }
}
function Bundle-Xml([string] $folder) {
    $xml = [Text.StringBuilder]::new()
    foreach ($entry in Get-ChildItem -LiteralPath $folder | Sort-Object Name) {
        if ($entry.Name -eq 'portable' -or $entry.Name -eq 'ElectrowaveData') { continue }
        $relative = $entry.FullName.Substring($bundle.Length).TrimStart('\')
        $id = Stable-Id $relative
        if ($entry.PSIsContainer) {
            [void] $xml.Append('<Directory Id="D' + $id + '" Name="' + (Escape-Xml $entry.Name) + '">')
            [void] $xml.Append((Bundle-Xml $entry.FullName))
            [void] $xml.Append('</Directory>')
        } else {
            [void] $xml.Append('<Component Id="C' + $id + '" Guid="*" Bitness="always64"><File Id="F' + $id + '" Source="' + (Escape-Xml $entry.FullName) + '" KeyPath="yes" /></Component>')
        }
    }
    return $xml.ToString()
}
$files = Bundle-Xml $bundle
$icon = Escape-Xml (Join-Path $repo 'windows/runner/resources/app_icon.ico')
$source = @"
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">
  <Package Name="Electrowave" Manufacturer="Electrowave contributors" Version="$appVersion" UpgradeCode="A77430BD-64C4-4A83-87B8-494702F39125" Scope="perUser" InstallerVersion="500">
    <!-- Remove the old version only once the new one is installed, so a failed
         update leaves it alone. Files are then replaced in place: "a" replaces
         them even when a library changed without a new version number. -->
    <MajorUpgrade Schedule="afterInstallFinalize" AllowSameVersionUpgrades="yes" DowngradeErrorMessage="A newer version of Electrowave is already installed." />
    <Property Id="REINSTALLMODE" Value="amus" />
    <MediaTemplate EmbedCab="yes" CompressionLevel="high" />
    <Icon Id="AppIcon" SourceFile="$icon" />
    <Property Id="ARPPRODUCTICON" Value="AppIcon" />
    <UIRef Id="ElectrowaveSetup" />
    <StandardDirectory Id="LocalAppDataFolder">
      <Directory Id="ProgramsFolder" Name="Programs">
        <Directory Id="INSTALLFOLDER" Name="Electrowave">
          $files
          <Component Id="Associations" Guid="*">
            <RegistryValue Root="HKCU" Key="Software\Classes\Electrowave.Audio" Type="string" Value="Electrowave audio file" KeyPath="yes" />
            <RegistryValue Root="HKCU" Key="Software\Classes\Electrowave.Audio\DefaultIcon" Type="string" Value="[INSTALLFOLDER]electrowave.exe,0" />
            <RegistryValue Root="HKCU" Key="Software\Classes\Electrowave.Audio\shell\open\command" Type="string" Value="&quot;[INSTALLFOLDER]electrowave.exe&quot; &quot;%1&quot;" />
            <RegistryValue Root="HKCU" Key="Software\Classes\.mp3\OpenWithProgids" Name="Electrowave.Audio" Type="string" Value="" />
            <RegistryValue Root="HKCU" Key="Software\Classes\.flac\OpenWithProgids" Name="Electrowave.Audio" Type="string" Value="" />
            <RegistryValue Root="HKCU" Key="Software\Classes\.m3u8\OpenWithProgids" Name="Electrowave.Audio" Type="string" Value="" />
          </Component>
        </Directory>
      </Directory>
    </StandardDirectory>
    <StandardDirectory Id="ProgramMenuFolder">
      <Directory Id="AppMenuFolder" Name="Electrowave">
        <Component Id="StartMenu" Guid="*">
          <Shortcut Id="StartShortcut" Name="Electrowave" Target="[INSTALLFOLDER]electrowave.exe" WorkingDirectory="INSTALLFOLDER" Icon="AppIcon" />
          <Shortcut Id="UninstallShortcut" Name="Uninstall Electrowave" Target="[SystemFolder]msiexec.exe" Arguments="/x [ProductCode]" />
          <RemoveFolder Id="RemoveAppMenuFolder" On="uninstall" />
          <RegistryValue Root="HKCU" Key="Software\Electrowave" Name="Installed" Type="integer" Value="1" KeyPath="yes" />
        </Component>
      </Directory>
    </StandardDirectory>
    <Feature Id="MainFeature" Title="Electrowave" Level="1">
      <ComponentGroupRef Id="BundleComponents" />
    </Feature>
  </Package>
  <Fragment>
    <ComponentGroup Id="BundleComponents">
      <ComponentRef Id="Associations" />
      <ComponentRef Id="StartMenu" />
      $((Get-ChildItem -LiteralPath $bundle -Recurse -File | Where-Object { $_.Name -ne 'portable' -and $_.FullName -notlike '*\ElectrowaveData\*' } | ForEach-Object { '<ComponentRef Id="C' + (Stable-Id $_.FullName.Substring($bundle.Length).TrimStart('\')) + '" />' }) -join "`n")
    </ComponentGroup>
  </Fragment>
</Wix>
"@
$sourceFile = Join-Path $output 'electrowave.wxs'
[IO.File]::WriteAllText($sourceFile, $source, [Text.UTF8Encoding]::new($false))
& $compilerPath build $sourceFile (Join-Path $PSScriptRoot 'installer-ui.wxs') `
    -loc (Join-Path $PSScriptRoot 'installer-ui.wxl') -culture en-US -ext $uiExtension `
    -d "DialogImage=$dialogImage" -d "BannerImage=$bannerImage" `
    -arch x64 -o (Join-Path $output 'electrowave-setup.msi')
if ($LASTEXITCODE -ne 0) { throw "Installer compilation failed ($LASTEXITCODE)" }
& (Join-Path $PSScriptRoot 'verify-installer.ps1')

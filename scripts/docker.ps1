# Dot-sourced helper: makes sure `docker` is callable in this PowerShell session.
# Docker Desktop installed per user does not always add its CLI to PATH. This only changes
# PATH for the current process; nothing on the system is modified.
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\DockerDesktop\resources\bin"),
        (Join-Path $env:ProgramFiles "Docker\Docker\resources\bin")
    )
    foreach ($dir in $candidates) {
        if (Test-Path (Join-Path $dir "docker.exe")) {
            $env:Path = "$dir;$env:Path"
            Write-Host "Using Docker CLI from $dir (not on PATH)" -ForegroundColor DarkGray
            break
        }
    }
}
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    throw "docker CLI not found. Install/start Docker Desktop or add docker.exe to PATH."
}

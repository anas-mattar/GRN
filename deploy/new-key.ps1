# Prints a new random access key (32 random bytes, URL-safe text). Use it to replace a key in .env,
# for example when a phone is lost; then restart: docker compose up -d
$bytes = New-Object byte[] 32
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($bytes)
$rng.Dispose()
[Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')

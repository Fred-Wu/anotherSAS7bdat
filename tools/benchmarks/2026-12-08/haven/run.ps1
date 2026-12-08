$ErrorActionPreference = 'Stop'
$root = 'C:\MHLL\MyPackages\AnotherSAS7bdat\.work\pr21-haven-benchmark'
$rscript = 'C:\Users\60168126\AppData\Local\Programs\R\R-4.6.1\bin\Rscript.exe'
$env:LC_ALL = 'C'
New-Item -ItemType Directory -Force "$root\samples", "$root\logs" | Out-Null
foreach ($round in 1..3) {
    $datasets = if ($round -eq 2) { @('mixed292','dense92') } else { @('dense92','mixed292') }
    foreach ($dataset in $datasets) {
        $name = "$dataset.$round"
        & $rscript --vanilla "$root\sample.R" $root $dataset $round *> "$root\logs\$name.log"
        if ($LASTEXITCODE -ne 0) { Get-Content -LiteralPath "$root\logs\$name.log"; throw "Benchmark failed: $name" }
        Get-Content -LiteralPath "$root\logs\$name.log" -Tail 1
    }
}

$ErrorActionPreference = 'Stop'
$root = 'C:\MHLL\MyPackages\AnotherSAS7bdat\.work\pr21-default-benchmark'
$rscript = 'C:\Users\60168126\AppData\Local\Programs\R\R-4.6.1\bin\Rscript.exe'
$env:LC_ALL = 'C'
$cases = @(
    @{ variant = 'cran009'; mode = 'read' },
    @{ variant = 'branch'; mode = 'read' },
    @{ variant = 'branch'; mode = 'read_all' },
    @{ variant = 'cran009'; mode = 'parquet' },
    @{ variant = 'branch'; mode = 'parquet' }
)
New-Item -ItemType Directory -Force "$root\outputs", "$root\samples", "$root\logs" | Out-Null
foreach ($round in 1..3) {
    $datasets = if ($round -eq 2) { @('mixed292','dense92') } else { @('dense92','mixed292') }
    foreach ($dataset in $datasets) {
        $order = switch ($round) { 1 { @(0,1,2,3,4) }; 2 { @(4,3,2,1,0) }; 3 { @(2,0,1,4,3) } }
        if ($dataset -eq 'mixed292') { [array]::Reverse($order) }
        foreach ($index in $order) {
            $case = $cases[$index]
            $name = "$dataset.$($case.variant).$($case.mode).$round"
            & $rscript --vanilla "$root\sample.R" $root $dataset $case.variant $case.mode $round *> "$root\logs\$name.log"
            if ($LASTEXITCODE -ne 0) { Get-Content -LiteralPath "$root\logs\$name.log"; throw "Benchmark failed: $name" }
            Get-Content -LiteralPath "$root\logs\$name.log" -Tail 1
        }
    }
}

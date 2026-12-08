# Platform checks

Pull requests that change files outside Markdown and `man/` run five Ubuntu
checks. A new commit cancels the previous run for that pull request. Manual
**R-CMD-check** runs and release checks also run five Debian and Fedora jobs. Each job runs
`R CMD check --as-cran --no-manual`, fails on warnings or errors, and uploads
its check log.

| Runs | Platform | R | Coverage |
| --- | --- | --- | --- |
| All | Ubuntu | release, oldrel-1, devel | Current dependencies with Parquet |
| All | Ubuntu 22.04 | 4.1 | Minimum dependencies with Parquet |
| All | Ubuntu 24.04 | 4.4 | Minimum dependencies with Parquet |
| Manual and release | Debian (R-hub `debian-clang`) | devel | GCC/libstdc++ and Clang 23/libc++, each with Parquet |
| Manual and release | Fedora (R-hub `gcc16`) | devel | GCC/libstdc++ and Clang/libc++, each with Parquet |
| Manual and release | Debian (R-hub `debian-clang`) | devel | GCC/libstdc++ with Arrow built without Parquet |

The Ubuntu R-release job also checks ReadStat text allocation, cleanup,
empty-string conversion, and the native character buffer's sparse and dense
representations.
Run `Rscript tools/test-readstat-text-allocation.R`,
`Rscript tools/test-readstat-empty-string.R`, and
`Rscript tools/test-native-character-buffer.R` from the repository root with GCC
on `PATH`, or set `CC` and `CXX` to compatible Clang executables.

The Ubuntu release pull-request job also builds the PR base and candidate in
separate temporary libraries. It compares the same SAS files (all three
bundled codecs, mixed-density Unicode, all missing tags, legacy encoding
and conversion failures) through the existing chunk and callback readers,
and uses the base's single-chunk result as the new full-read oracle.
The comparison includes metadata, exact numeric bytes, character encodings,
row boundaries, early termination and Parquet output.

## Windows and macOS

The maintainer starts each Windows or macOS check manually. To submit directly
from R after a local package check passes, run the command for the desired
target from the repository root.

| Target | Command |
| --- | --- |
| Windows R-release | `devtools::check_win_release(manual = FALSE, webform = TRUE)` |
| Windows R-oldrelease | `devtools::check_win_oldrelease(manual = FALSE, webform = TRUE)` |
| Windows R-devel | `devtools::check_win_devel(manual = FALSE, webform = TRUE)` |
| macOS R-devel | `devtools::check_mac_devel(manual = FALSE)` |

To submit a branch from GitHub, open **Actions → Submit to R builders → Run
workflow** and select the branch and target. Each dispatch submits one source
package. Win-builder emails the check log link to the package maintainer.
Mac Builder currently offers R-devel on Apple silicon and returns a results URL
in the submission log. The external checks finish independently of the GitHub
release workflow. [Win-builder](https://win-builder.r-project.org/) ·
[Mac Builder](https://mac.r-project.org/macbuilder/submit.html)

## Dependency bounds

| Dependency | Minimum | Reason |
| --- | --- | --- |
| R | 4.1.0 | Supported R baseline; all pinned direct dependencies support it. |
| Rcpp | 1.0.14 | Supported native-build baseline incorporating the R 4.5 API compatibility fixes. Keep `Imports` and `LinkingTo` in sync. |
| hms | 0.5.0 | Introduced the imported `new_hms()` constructor. |
| utils | Bundled with R | Progress-bar and package-version APIs; no separate package version needed. |
| testthat | 3.3.0 | Supports our mocking APIs and removes legacy C mocking code that fails to compile with newer R. |
| haven | 2.5.5 | Test-fixture reader/writer and tagged NAs; includes ReadStat fixes for stricter GCC diagnostics. |
| arrow | 18.1.0 | First CRAN release with `ParquetFileWriter$WriteBatch()`. Parquet support is also required. |

The minimum-dependency jobs pin every versioned direct dependency, then run
`verify-minimum-dependencies.R` to compare the installed versions with
`DESCRIPTION`. This fails on accidental upgrades or stale workflow pins.
R 4.1 checks the declared R baseline. R 4.4 exercises the same pins on a
newer R that can still build the archived native dependencies.

Arrow and haven remain optional: ordinary SAS reading does not require either.
Parquet conversion rejects old Arrow versions before checking capabilities or
opening files; examples and integration tests use the same minimum. The
package itself needs C++17, threads, and iconv; optional Arrow source builds
can have additional compiler/library requirements determined by Arrow's version.

Sources: [Arrow 18.1.0 release notes](https://arrow.apache.org/docs/18.1/r/news/index.html),
[hms release notes](https://hms.tidyverse.org/news/index.html),
[testthat release notes](https://testthat.r-lib.org/news/index.html),
[haven release notes](https://haven.tidyverse.org/news/index.html), and
[Rcpp release notes](https://github.com/RcppCore/Rcpp/blob/master/inst/NEWS.Rd).

## Linux toolchains

The Debian and Fedora jobs build dependencies, including Rcpp, haven, and
Arrow, from source with the selected compiler. Clang uses libc++, as on CRAN's
Fedora Clang machine. Each job verifies the expected Parquet capability before
running the tests.

The container scripts can also run locally in the corresponding R-hub image:

```sh
export CI_COMPILER=clang       # gcc or clang
export CI_ARROW=parquet        # parquet or no-parquet
export R_MAKEVARS_USER=/tmp/anotherSAS7bdat-ci.Makevars
export R_LIBS_USER=/tmp/anotherSAS7bdat-ci-library
bash tools/ci/setup-linux.sh
Rscript tools/ci/install-dependencies.R
Rscript -e 'rcmdcheck::rcmdcheck(args=c("--no-manual", "--as-cran"), error_on="warning")'
```

Use a disposable container: setup installs system dependencies and writes the
specified Makevars and package library. The `tools` directory is excluded from
the CRAN source package.

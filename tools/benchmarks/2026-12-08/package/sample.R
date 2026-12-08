args <- commandArgs(TRUE)
root <- normalizePath(args[1L],winslash='/',mustWork=TRUE)
dataset <- args[2L]; variant <- args[3L]; mode <- args[4L]; round <- as.integer(args[5L])
library(anotherSAS7bdat,lib.loc=file.path(root,'libraries',variant))
stopifnot(as.character(packageVersion('anotherSAS7bdat')) == if(variant=='cran009') '0.0.9' else '0.1.0')
stopifnot(requireNamespace('arrow',quietly=TRUE),arrow::arrow_with_parquet(),
          requireNamespace('data.table',quietly=TRUE),requireNamespace('digest',quietly=TRUE))
path <- file.path(root,dataset,'common.sas7bdat')
expected <- readRDS(file.path(root,dataset,'common-expected.rds'))
output <- file.path(root,'outputs',paste(dataset,variant,mode,round,'parquet',sep='.'))
stopifnot(!file.exists(output))
run <- switch(mode,
 read=function() {
  chunks <- list()
  status <- sas7bdat_read(path,callback=function(chunk) {
   chunks[[length(chunks)+1L]] <<- chunk
  })
  stopifnot(status$completed,status$rows==expected$rows)
  data.table::setDF(data.table::rbindlist(chunks,use.names=TRUE))
 },
 read_all=function() sas7bdat_read_all(path),
 parquet=function() sas7bdat_to_parquet(path,output))
warmup <- run()
rm(warmup)
if(file.exists(output)) unlink(output)
invisible(gc())
elapsed <- system.time(value <- run(),gcFirst=FALSE)[['elapsed']]
output_bytes <- NA_real_
if(mode=='parquet') {
 stopifnot(value$completed,value$rows==expected$rows)
 output_bytes <- file.size(output)
 value <- arrow::read_parquet(output)
}
value_hash <- function(x) digest::digest(if(is.character(x)) enc2utf8(as.character(x)) else as.numeric(x),algo='sha256')
value_type <- function(x) {
 if(inherits(x,'Date')) 'date' else if(inherits(x,'POSIXct')) 'datetime'
 else if(is.character(x)) 'character' else 'numeric'
}
stopifnot(nrow(value)==expected$rows,identical(names(value),expected$names),
 identical(vapply(value,value_hash,''),expected$values),
 identical(vapply(value,value_type,''),expected$types))
sample <- data.frame(dataset,variant,mode,round,seconds=elapsed,rows=nrow(value),
 columns=ncol(value),output_bytes,validated=TRUE)
write.csv(sample,file.path(root,'samples',paste(dataset,variant,mode,round,'csv',sep='.')),row.names=FALSE)
if(file.exists(output)) unlink(output)
cat(dataset,variant,mode,'round',round,':',elapsed,'seconds; all column hashes and types verified\n')

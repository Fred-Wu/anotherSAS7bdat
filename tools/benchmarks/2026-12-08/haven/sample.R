args <- commandArgs(TRUE)
root <- normalizePath(args[1L],winslash='/',mustWork=TRUE)
dataset <- args[2L]; round <- as.integer(args[3L])
stopifnot(requireNamespace('haven',quietly=TRUE),requireNamespace('digest',quietly=TRUE),
 requireNamespace('arrow',quietly=TRUE),requireNamespace('data.table',quietly=TRUE))
path <- file.path(root,dataset,'common.sas7bdat')
expected <- readRDS(file.path(root,dataset,'common-expected.rds'))
previous <- readRDS(file.path(dirname(root),'pr21-default-benchmark',dataset,'common-expected.rds'))
stopifnot(identical(expected,previous))
run <- function() haven::read_sas(path)
warmup <- run()
rm(warmup)
invisible(gc())
seconds <- system.time(value <- run(),gcFirst=FALSE)[['elapsed']]
value_hash <- function(x) digest::digest(if(is.character(x)) enc2utf8(as.character(x)) else as.numeric(x),algo='sha256')
value_type <- function(x) {
 if(inherits(x,'Date')) 'date' else if(inherits(x,'POSIXct')) 'datetime'
 else if(is.character(x)) 'character' else 'numeric'
}
stopifnot(nrow(value)==expected$rows,identical(names(value),expected$names),
 identical(vapply(value,value_hash,''),expected$values),
 identical(vapply(value,value_type,''),expected$types))
sample <- data.frame(dataset,version=as.character(packageVersion('haven')),mode='haven::read_sas',
 round,seconds,rows=nrow(value),columns=ncol(value),validated=TRUE)
write.csv(sample,file.path(root,'samples',paste(dataset,round,'csv',sep='.')),row.names=FALSE)
cat(dataset,'haven',sample$version,'round',round,':',seconds,'seconds; all column hashes and types verified\n')

# Adds 200 sparse diagnosis columns to the original 92-column dataset.
# Run second: Rscript generate_mixed292.R /path/to/data
# Requires data.table, haven and digest; generate_dense92.R must run first.
# Four groups of 50: first two fields 98% filled, other 48 fields 5% filled.
# Creates mixed292/common.sas7bdat and validation metadata.
root <- normalizePath(commandArgs(TRUE)[1L],mustWork=TRUE)
.libPaths(c(file.path(root,'libraries','deps'),.libPaths()))
library(data.table)
setDTthreads(1L)
value_hash <- function(x) digest::digest(if(is.character(x)) enc2utf8(as.character(x)) else as.numeric(x),algo='sha256')
value_type <- function(x) {
  if(inherits(x,'Date')) 'date' else if(inherits(x,'POSIXct')) 'datetime'
  else if(is.character(x)) 'character' else 'numeric'
}
expected <- readRDS(file.path(root,'dense92','common-expected.rds'))
data <- as.data.table(haven::read_sas(file.path(root,'dense92','common.sas7bdat')))
stopifnot(identical(names(data),expected$names),
  identical(vapply(data,value_hash,''),expected$values),
  identical(vapply(data,value_type,''),expected$types))
cat('Original 92 columns verified before combining\n'); flush.console()
rows <- expected$rows
columns <- sprintf('g%d_dx%02d',rep(1:4,each=50),rep(1:50,4))
principal <- rep(1:50,4)<=2L
codes <- c('I10','E119','J189','F329','F419','I489','I509','N179','N189','J449',
 'J459','K219','K590','R073','R104','R060','R509','R559','R42','R51',
 'E785','E039','E669','D649','I251','I639','G409','G459','M549','M179',
 'M819','N390','K529','K729','K802','B349','A099','L039','L899','Z038',
 'F102','F209','F319','F431','F609','T509','S099','S720','C189','C209')
counts <- as.integer(rows*ifelse(principal,0.98,0.05))
set.seed(20261207)
for(j in seq_along(columns)) {
 x <- rep('',rows)
 at <- sample.int(rows,counts[j])
 x[at] <- sample(codes,counts[j],replace=TRUE)
 set(data,j=columns[j],value=x)
}
rm(x,at); invisible(gc())
stopifnot(ncol(data)==292L, nrow(data)==rows)
hashes <- vapply(data,value_hash,'')
stopifnot(identical(hashes[expected$names],expected$values))
cat('Original 92 columns unchanged; 200 diagnosis columns added\n'); flush.console()
directory <- file.path(root,'mixed292')
dir.create(directory,showWarnings=FALSE)
path <- file.path(directory,'common.sas7bdat')
stopifnot(!file.exists(path))
haven::write_sas(data,path)
saveRDS(list(rows=rows,names=names(data),values=hashes,types=vapply(data,value_type,'')),
 file.path(directory,'common-expected.rds'))
fwrite(data.table(column=names(data),type=vapply(data,value_type,''),
 missing=vapply(data,function(x)sum(is.na(x)),integer(1)),
 blank=vapply(data,function(x)if(is.character(x))sum(x=='',na.rm=TRUE) else 0L,integer(1))),
 file.path(directory,'columns.csv'))
cat('Generated',rows,'x',ncol(data),';',file.size(path),'bytes\n')

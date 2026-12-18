# Shared database connection for the R models.
suppressPackageStartupMessages({ library(DBI); library(RPostgres) })

gw_connect <- function() {
  dbConnect(
    Postgres(),
    dbname   = Sys.getenv("PGDATABASE", "gridwatch"),
    host     = Sys.getenv("PGHOST", "localhost"),
    user     = Sys.getenv("PGUSER", Sys.getenv("USER")),
    password = Sys.getenv("PGPASSWORD", "")
  )
}

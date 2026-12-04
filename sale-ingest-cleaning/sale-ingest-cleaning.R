# Script that reads one or more pipe-delimited sale files extracted from IDOR's
# MyDec service, filters for only `S` (sale) and `A` (additional PIN) records,
# and cleans those records by deduplicating them and truncating string fields
# that exceed the field's character length limit.
#
# Reads `.txt` files from `input/`, and writes a consolidated `.txt` file to
# `output/`.
#
# Expects to find metadata files in `metadata/`, but these files are not kept
# under version control since they represent draft work. Before you run the
# script, copy over those files from the corresponding O Drive location.
#
# Suppress package warnings during import to keep the console clean, since we
# print summary stats about sales to the console
suppressPackageStartupMessages({
  library(DBI)
  library(dplyr)
  library(glue)
  library(openxlsx)
  library(purrr)
  library(readr)
  library(stringr)
  library(noctua)
  library(tibble)
  library(tidyr)
})

# Whether to compare records to those already in iasworld, dropping unchanged
# records and flagging edited records and stale PINs for review
COMPARE_EXISTING_IAS_SALES <- TRUE

# Metadata files to help us truncate fields properly
CV_LENGTH_FILE <- file.path("metadata", "cv_length.csv")
IDOR_TO_IASWORLD_FIELD_MAPPING_FILE <- file.path(
  "metadata",
  "idor_to_iasworld_field_mapping.xlsx"
)

# IDOR deed type codes (S record field 19), the matching iasWorld `instrtyp`
# codes, and a label for the review sheet. We use these values when
# `COMPARE_EXISTING_IAS_SALES` is enabled to check whether deed types have
# changed for existing sales in ias
DEED_TYPES <- tibble(
  mydec = c("W", "T", "Q", "E", "O", "B"),
  ias = c("01", "02", "03", "04", "05", "06"),
  label = c(
    "Warranty", "Trustee", "Quit claim", "Executor", "Other",
    "Beneficial interest"
  )
)

# Fail fast if any metadata files are missing
missing_metadata <- c(CV_LENGTH_FILE, IDOR_TO_IASWORLD_FIELD_MAPPING_FILE)
missing_metadata <- missing_metadata[!file.exists(missing_metadata)]
if (length(missing_metadata) > 0) {
  stop(
    "Missing required metadata file(s): ",
    paste(missing_metadata, collapse = ", "),
    ". Copy them from the corresponding O Drive location.",
    call. = FALSE
  )
}

# Ingest pipe-delimited IDOR sale files from IT
sales <- list.files(
  path = "input", full.names = TRUE, pattern = ".txt"
) %>%
  map(\(file) {
    readLines(file) %>%
      data.frame("all_data" = .)
  }) %>%
  bind_rows() %>%
  filter(substr(all_data, 1, 1) %in% c("S", "A")) %>%
  distinct()

# Key fields that we compare between MyDec and ias to detect edits to existing
# sales. `ias_col` and `mydec_col` name the columns of the normalized ias and
# MyDec data frames built below, and `format` renders a value for the review
# sheet.
format_price <- \(x) {
  ifelse(
    is.na(x),
    "",
    paste0(
      "$",
      format(
        x,
        big.mark = ",", scientific = FALSE, trim = TRUE
      )
    )
  )
}
format_deed <- \(x) {
  label <- DEED_TYPES$label[match(x, DEED_TYPES$ias)]
  ifelse(is.na(label), as.character(x), label)
}
format_date <- \(x) as.character(x)
KEY_FIELDS <- list(
  list(
    name = "Sale price", ias_col = "price", mydec_col = "price",
    format = format_price
  ),
  list(
    name = "Deed type", ias_col = "instrtyp", mydec_col = "instrtyp",
    format = format_deed
  ),
  list(
    name = "Sale date", ias_col = "saledt", mydec_col = "saledt",
    format = format_date
  )
)

# Column names for the review sheet, which our stakeholders use to resolve
# discrepancies between ias and MyDec.
REVIEW_COLUMNS <- c(
  "Doc. No.", "Sale Date", "Recording Date", "PIN", "Issue Type",
  "Changed Field", "ias Value", "MyDec Value", "PIN Status",
  "MyDec PIN count", "ias PIN count"
)

# Base URL for the Clerk's document search page, indexed by PIN. We use this
# in the review sheet to help our sale ingest manager find raw deeds.
CLERK_PIN_URL <- "https://crs.cookcountyclerkil.gov/Search/ResultByPin?id1="

# Doc numbers that have trailing "D" characters should match, regardless of
# whether the trailing "D" is present on one side. This is a data discrepancy
# that we've noticed in the past.
normalize_doc <- \(x) str_remove(toupper(trimws(x)), "D+$")
normalize_pin <- \(x) str_remove_all(x, "[^0-9]")

# Optionally compare the MyDec records to sales already in ias. We match both S
# and A records to ias sales on document number (IDOR field 4) and PIN (IDOR
# field 14 for S records, field 6 for A records). Matching on PIN rather than
# excluding whole document numbers matters because an earlier upload may have
# been cut off partway through a multi-PIN sale, so only some of its PINs may
# have made it in.
#
# Records whose document number and PIN are already in ias are dropped, unless
# they are S records whose key fields (sale price, deed type, sale date) differ
# from ias, which IDOR has presumably edited. Records with a PIN that isn't in
# ias are kept. Documents with changed key fields, or with a PIN in ias that
# isn't in MyDec, are listed in a review sheet for the sale ingest manager.
n_ias_excluded <- c(total = 0L, S = 0L, A = 0L)
review <- NULL
doc_counts <- NULL
if (COMPARE_EXISTING_IAS_SALES) {
  conn <- dbConnect(noctua::athena(), rstudio_conn_tab = FALSE)
  ias_sales <- dbGetQuery(
    conn,
    "SELECT DISTINCT
      instruno,
      parid,
      price,
      instrtyp,
      saledt
    FROM iasworld.sales
    WHERE cur = 'Y'
      AND deactivat IS NULL
      AND instruno IS NOT NULL
      AND parid IS NOT NULL"
  ) %>%
    transmute(
      doc = normalize_doc(instruno),
      pin = normalize_pin(parid),
      key = paste(doc, pin),
      # Coalesce missing prices to 0. We do this on the MyDec side as well,
      # since missing prices are inconsistently notated in both data sources.
      price = coalesce(as.numeric(price), 0),
      instrtyp = na_if(trimws(instrtyp), ""),
      saledt = as.Date(substr(as.character(saledt), 1, 10))
    ) %>%
    distinct()
  dbDisconnect(conn)
  existing_doc_pins <- distinct(ias_sales, key)

  # Record row counts before we filter, for our summary report
  n_before <- nrow(sales)
  type_before <- table(factor(substr(sales$all_data, 1, 1), c("S", "A")))

  # Extract columns that are necessary for comparison from the pipe-delimited
  # MyDec ingest file
  sales <- sales %>%
    mutate(
      type = substr(all_data, 1, 1),
      doc_raw = trimws(str_split_i(all_data, fixed("|"), 4)),
      doc = normalize_doc(doc_raw),
      pin = normalize_pin(if_else(
        type == "S",
        str_split_i(all_data, fixed("|"), 14),
        str_split_i(all_data, fixed("|"), 6)
      )),
      key = paste(doc, pin)
    )

  # Only keep the ias sales that share a document number with MyDec, which
  # makes the row-wise comparisons below much cheaper
  ias_sales <- filter(ias_sales, doc %in% sales$doc)
  ias_by_doc <- split(ias_sales, ias_sales$doc)

  # Extract key fields for each MyDec S record, normalized to match the ias
  # columns
  mydec_s <- sales %>%
    filter(type == "S", doc %in% ias_sales$doc) %>%
    transmute(
      doc, doc_raw, pin, key,
      price = coalesce(
        str_split_i(all_data, fixed("|"), 62) %>%
          as.numeric(),
        0
      ),
      instrtyp = {
        code <- na_if(
          str_split_i(all_data, fixed("|"), 19) %>%
            toupper() %>%
            trimws(),
          ""
        )
        coalesce(DEED_TYPES$ias[match(code, DEED_TYPES$mydec)], code)
      },
      saledt = as.Date(str_split_i(all_data, fixed("|"), 18), "%m%d%Y")
    ) %>%
    distinct()

  # Compare each S record to the ias rows for the same doc and PIN, falling
  # back to every ias row for the doc if the PIN isn't in ias yet since the key
  # fields describe the sale as a whole. We count a field as being changed if
  # none of those ias rows have the MyDec value.
  changed_fields <- pmap(mydec_s, function(doc, doc_raw, pin, key, ...) {
    mydec_row <- list(...)
    ias_rows <- ias_by_doc[[doc]]
    if (any(ias_rows$key == key)) ias_rows <- ias_rows[ias_rows$key == key, ]
    map(KEY_FIELDS, function(field) {
      mydec_value <- mydec_row[[field$mydec_col]]
      ias_values <- ias_rows[[field$ias_col]]
      if (mydec_value %in% ias_values) {
        return(NULL)
      }
      tibble(
        doc, doc_raw, pin, key,
        issue_type = "Changed field",
        changed_field = field$name,
        ias_value = paste(unique(field$format(ias_values)), collapse = "; "),
        mydec_value = field$format(mydec_value)
      )
    }) %>%
      bind_rows()
  }) %>%
    bind_rows()
  if (nrow(changed_fields) == 0) {
    changed_fields <- tibble(
      doc = character(), doc_raw = character(), pin = character(),
      key = character(), issue_type = character(),
      changed_field = character(), ias_value = character(),
      mydec_value = character()
    )
  }

  # PINs on each doc according to MyDec (S and A records) and ias. A doc has a
  # new PIN if MyDec has a PIN for it that ias doesn't, and has a stale PIN if
  # ias has a PIN for it that MyDec doesn't. Only stale PINs need review, since
  # they may need to be deleted from the sale in ias, whereas new PINs are
  # uploaded as-is. We list every PIN on docs with a stale PIN so that a
  # reviewer can see the full picture.
  mydec_pins <- sales %>%
    filter(doc %in% ias_sales$doc) %>%
    distinct(doc, doc_raw, pin) %>%
    group_by(doc, pin) %>%
    slice(1) %>%
    ungroup() %>%
    mutate(in_mydec = TRUE)

  ias_pins <- ias_sales %>%
    distinct(doc, pin) %>%
    mutate(in_ias = TRUE)

  new_pin_docs <- mydec_pins %>%
    anti_join(ias_pins, by = c("doc", "pin")) %>%
    distinct(doc) %>%
    pull(doc)

  stale_pin_docs <- ias_pins %>%
    filter(doc %in% mydec_pins$doc) %>%
    anti_join(mydec_pins, by = c("doc", "pin")) %>%
    distinct(doc) %>%
    pull(doc)

  # Map each normalized doc to one raw doc number as IDOR wrote it, to display
  # on the review sheet. We need this because ias-only PINs have no raw doc
  # number, and slice(1) picks one form if MyDec has several (e.g. 123 / 123D).
  doc_names <- mydec_pins %>%
    distinct(doc, doc_raw) %>%
    group_by(doc) %>%
    slice(1) %>%
    ungroup()

  stale_pins <- full_join(mydec_pins, ias_pins, by = c("doc", "pin")) %>%
    filter(doc %in% stale_pin_docs) %>%
    mutate(
      in_mydec = coalesce(in_mydec, FALSE),
      in_ias = coalesce(in_ias, FALSE),
      pin_status = case_when(
        in_mydec & in_ias ~ "MyDec and ias",
        in_mydec ~ "MyDec only",
        TRUE ~ "ias only"
      )
    ) %>%
    group_by(doc) %>%
    mutate(
      mydec_pin_count = sum(in_mydec),
      ias_pin_count = sum(in_ias)
    ) %>%
    ungroup() %>%
    select(-doc_raw) %>%
    left_join(doc_names, by = "doc") %>%
    mutate(issue_type = "Stale PIN in ias") %>%
    select(
      doc, doc_raw, pin, issue_type, pin_status,
      mydec_pin_count, ias_pin_count
    )

  # Sale date (field 18) and recording date (field 3) for each doc, taken from
  # its S record, to help the reviewer find the sale
  doc_dates <- sales %>%
    filter(type == "S", doc %in% ias_sales$doc) %>%
    transmute(
      doc,
      sale_date = as.Date(str_split_i(all_data, fixed("|"), 18), "%m%d%Y"),
      recording_date = as.Date(str_split_i(all_data, fixed("|"), 3), "%m%d%Y")
    ) %>%
    group_by(doc) %>%
    slice(1) %>%
    ungroup()

  # Consolidate a dataframe containing all docs that need review
  review <- bind_rows(changed_fields, stale_pins) %>%
    left_join(doc_dates, by = "doc") %>%
    mutate(
      issue_order = if_else(issue_type == "Changed field", 1L, 2L),
      status_order = match(
        pin_status, c("MyDec only", "ias only", "MyDec and ias")
      )
    ) %>%
    arrange(doc_raw, issue_order, status_order, pin, changed_field) %>%
    transmute(
      `Doc. No.` = doc_raw,
      `Sale Date` = sale_date,
      `Recording Date` = recording_date,
      PIN = pin,
      `Issue Type` = issue_type,
      `Changed Field` = changed_field,
      `ias Value` = ias_value,
      `MyDec Value` = mydec_value,
      `PIN Status` = pin_status,
      `MyDec PIN count` = mydec_pin_count,
      `ias PIN count` = ias_pin_count
    )
  stopifnot(identical(names(review), REVIEW_COLUMNS))

  # Count docs by result. A doc can have more than one of the changed field,
  # new PIN, and stale PIN results, so those counts can overlap.
  all_docs <- unique(sales$doc)
  changed_docs <- unique(changed_fields$doc)
  doc_counts <- c(
    new = sum(!all_docs %in% ias_sales$doc),
    changed = length(changed_docs),
    stale_pin = length(stale_pin_docs),
    unchanged = sum(
      all_docs %in% ias_sales$doc &
        !all_docs %in% c(changed_docs, new_pin_docs, stale_pin_docs)
    )
  )

  # Drop records already in ias, but keep S records with changed key fields.
  sales <- sales %>%
    mutate(
      exclude = key %in% existing_doc_pins$key &
        !(type == "S" & key %in% changed_fields$key)
    )
  excluded_s <- sales %>%
    filter(exclude, type == "S") %>%
    transmute(
      saledt = as.Date(str_split_i(all_data, fixed("|"), 18), "%m%d%Y"),
      recorded = as.Date(str_split_i(all_data, fixed("|"), 3), "%m%d%Y")
    )
  sales <- sales %>%
    filter(!exclude) %>%
    select(all_data)

  # Count the number of each record type that remains after filtering, so that
  # we can include it in the summary report
  type_after <- table(factor(substr(sales$all_data, 1, 1), c("S", "A")))
  n_ias_excluded <- c(
    total = n_before - nrow(sales),
    S = as.integer(type_before[["S"]] - type_after[["S"]]),
    A = as.integer(type_before[["A"]] - type_after[["A"]])
  )

  message(glue(
    "Excluded {n_before - nrow(sales)} records already in iasworld.sales"
  ))
  if (nrow(excluded_s) > 0) {
    message(glue(
      "Excluded sale dates range from ",
      "{min(excluded_s$saledt)} to {max(excluded_s$saledt)}"
    ))
    message(glue(
      "Excluded sale recording dates range from ",
      "{min(excluded_s$recorded)} to {max(excluded_s$recorded)}"
    ))
    message()
  }
}

# Truncate fields to prevent them from causing errors during upload. We use two
# reference files: One to map IDOR fields to ias, and one to determine max field
# lengths based on table metadata in the Oracle DB. Note that we are only
# truncating varchar fields for now.
idor_sheet <- read.xlsx(
  IDOR_TO_IASWORLD_FIELD_MAPPING_FILE,
  sheet = "S - PTAX-203, A, B & ADD - test"
)

# The sheet holds two stacked tables: S records first, then A records. The A
# table begins at a repeat of the header row, i.e. a row whose first column is
# "Field #", the same label as the sheet's header cell (A1). Keep only the S
# table, which is everything above that row.
FIELD_NUM_LABEL <- "Field #"
header_rows <- which(trimws(idor_sheet[[1]]) == FIELD_NUM_LABEL)
if (length(header_rows) == 0) {
  stop(
    "Could not find the A-record header row ('", FIELD_NUM_LABEL,
    "') in the field mapping sheet.",
    call. = FALSE
  )
}
idor_map <- idor_sheet[seq_len(header_rows[1] - 1), ] %>%
  filter(str_detect(`iasw.table`, "CVLEG|CVTRAN")) %>%
  select(
    idor_field_num = `Field.#`,
    ias_table = `iasw.table`,
    ias_col = `CV411ILCOO.Mapping.-.iasw.field`
  ) %>%
  mutate(
    idor_field_num = paste0("all_data_", idor_field_num),
    ias_col = toupper(str_replace_all(trimws(ias_col), " ", "_")),
    ias_table = str_extract(ias_table, "CVTRAN|CVLEG")
  )

# Join the IDOR mappings to their associated column lengths as a named vector
col_maps <- idor_map %>%
  left_join(
    # See oracle_query.sql for source of the following data.
    read_csv(CV_LENGTH_FILE, col_types = "ccci"),
    by = c("ias_table", "ias_col")
  ) %>%
  filter(data_type == "VARCHAR2") %>%
  select(idor_field_num, data_length) %>%
  deframe()

# We split the data in two since A and S records have a different number of
# fields and won't map to a single dataframe. We make sure to record the row of
# each record before splitting so that we can reassemble the data in the
# original order after truncating the fields.
pre_truncation <- sales$all_data
split <- sales %>%
  mutate(
    group = substr(all_data, 1, 1),
    row = row_number()
  ) %>%
  split(.$group)

# Separate and truncate the fields for the S records only, then reassemble the
# data into a single pipe-delimited field. The truncation is done using the
# col_maps vector created above, which contains the maximum length for each
# field.
split$S <- split$S %>%
  separate_wider_delim(
    cols = "all_data", delim = "|", names_sep = "_"
  ) %>%
  mutate(across(
    names(col_maps),
    ~ substr(.x, 1, col_maps[cur_column()])
  )) %>%
  unite(
    col = "all_data",
    starts_with("all_data_"),
    sep = "|"
  )

# Reassemble the data in the original order and output to a text file
output <- split %>%
  bind_rows() %>%
  arrange(row) %>%
  select(all_data)

writeLines(
  output$all_data,
  file.path("output", glue("cleaned_sales_{Sys.Date()}.txt"))
)

# Compare the raw input to the cleaned output, printing a deduplication summary
# to the console and writing an Excel report to `output/` that we can share
# with stakeholders.
raw <- list.files(path = "input", full.names = TRUE, pattern = ".txt") %>%
  map(readLines) %>%
  unlist()
raw_sa <- raw[substr(raw, 1, 1) %in% c("S", "A")]
uniq_sa <- unique(raw_sa)
# Quick helper function to count the number of records in a file for a specific
# line type, e.g. S (sale) or A (additional PIN)
type_n <- function(lines, line_type) sum(substr(lines, 1, 1) == line_type)

summary_rows <- tibble(
  metric = c(
    "Total input lines",
    "- Non-S/A lines dropped",
    "= S/A records in input",
    "- Duplicates removed",
    "- Records already in iasWorld",
    "= Total unique output rows",
    "",
    "Total input S records",
    "- Duplicate S records",
    "- S records already in iasWorld",
    "= Total unique S records",
    "",
    "Total input A records",
    "- Duplicate A records",
    "- A records already in iasWorld",
    "= Total unique A records",
    ""
  ),
  value = c(
    length(raw),
    length(raw) - length(raw_sa),
    length(raw_sa),
    length(raw_sa) - length(uniq_sa),
    n_ias_excluded[["total"]],
    nrow(output),
    "",
    type_n(raw_sa, "S"),
    type_n(raw_sa, "S") - type_n(uniq_sa, "S"),
    n_ias_excluded[["S"]],
    type_n(output$all_data, "S"),
    "",
    type_n(raw_sa, "A"),
    type_n(raw_sa, "A") - type_n(uniq_sa, "A"),
    n_ias_excluded[["A"]],
    type_n(output$all_data, "A"),
    ""
  ) %>%
    as.character()
)
cat(sprintf("%-36s %s\n", summary_rows$metric, summary_rows$value), sep = "")

a_unchanged <- identical(
  pre_truncation[substr(pre_truncation, 1, 1) == "A"],
  output$all_data[substr(output$all_data, 1, 1) == "A"]
)
cat(
  "Check: All A records are unchanged -",
  ifelse(a_unchanged, "TRUE", "FALSE")
)
cat("\n\n")

# Count per field of S records whose value changed during truncation
# `before` must hold the same records as `after` (post-exclusion,
# pre-truncation) so that the two lists align element by element
before <- strsplit(
  pre_truncation[substr(pre_truncation, 1, 1) == "S"], "|",
  fixed = TRUE
)
after <- strsplit(
  output$all_data[substr(output$all_data, 1, 1) == "S"], "|",
  fixed = TRUE
)
count_changed <- function(field_num) {
  mapply(
    function(x, y) {
      !is.na(x[field_num]) &&
        !identical(x[field_num], y[field_num])
    },
    before,
    after
  ) %>%
    sum()
}

truncation_report <- idor_map %>%
  inner_join(
    read_csv(CV_LENGTH_FILE, col_types = "ccci"),
    by = c("ias_table", "ias_col")
  ) %>%
  filter(data_type == "VARCHAR2") %>%
  select(idor_field_num, ias_table, ias_col, max_length = data_length) %>%
  mutate(
    idor_field_num = as.integer(str_remove(idor_field_num, "all_data_")),
    records_truncated = map_int(idor_field_num, count_changed)
  ) %>%
  filter(records_truncated > 0) %>%
  arrange(desc(records_truncated))

n_records <- sum(mapply(function(x, y) any(x != y), before, after))
n_fields <- truncation_report %>%
  distinct(idor_field_num, records_truncated) %>%
  pull(records_truncated) %>%
  sum()

summary_rows <- bind_rows(
  summary_rows,
  tibble(
    metric = c(
      "S records with at least one truncated field",
      "Total fields truncated (each IDOR field counted once)"
    ),
    value = as.character(c(n_records, n_fields))
  )
)
cat(
  sprintf(
    "%-55s %s\n",
    tail(summary_rows$metric, 2),
    tail(summary_rows$value, 2)
  ),
  sep = ""
)
cat("\n")
print(as.data.frame(truncation_report), row.names = FALSE)

# Summarize the comparison to iasWorld, counting by document number. A doc can
# be both changed and have a stale PIN, so these counts can overlap.
if (!is.null(review)) {
  review_summary_rows <- tibble(
    metric = c(
      "",
      "Doc numbers in input: New",
      "Doc numbers in input: Unchanged",
      "Doc numbers in input: Changed field",
      "Doc numbers in input: Stale PIN in ias",
      "Rows in review sheet"
    ),
    value = c("", as.character(c(
      doc_counts[["new"]], doc_counts[["unchanged"]],
      doc_counts[["changed"]], doc_counts[["stale_pin"]], nrow(review)
    )))
  )
  summary_rows <- bind_rows(summary_rows, review_summary_rows)
  cat("\n")
  cat(
    sprintf(
      "%-40s %s\n",
      review_summary_rows$metric[-1],
      review_summary_rows$value[-1]
    ),
    sep = ""
  )
}

# Write the summary and truncation counts (with caveats beside them) to sheets
report_file <- file.path(
  "output",
  glue("cleaned_sales_{Sys.Date()}_report.xlsx")
)
notes <- tibble(
  note = c(
    paste(
      "Field 11 (CVLEG ZIP1) is ZIP+4 being cut to 5 digits",
      "(e.g. 606170000 -> 60617), so it affects every S record and is expected."
    ),
    paste(
      "Fields 115 and 120 are mostly long names and 'name - company' strings",
      "cut at 40 characters."
    ),
    if (a_unchanged) "Only S records are truncated; A records are unchanged."
  )
)
# Values are stored as text for console printing, so convert them to integers
# (blank spacer rows become empty cells) for the workbook
sheets <- list(
  summary = mutate(summary_rows, value = as.integer(value)),
  truncation = truncation_report
)
if (!is.null(review)) {
  sheets$review <- review
}
comma_col <- c(summary = "value", truncation = "records_truncated")
header_style <- createStyle(textDecoration = "bold")
comma_style <- createStyle(numFmt = "#,##0")

wb <- createWorkbook()
iwalk(sheets, \(df, sheet) {
  addWorksheet(wb, sheet)
  # Format the review sheet as a table, unless it's empty since Excel can't
  # render a table with no rows
  if (sheet == "review" && nrow(df) > 0) {
    writeDataTable(wb, sheet, df, tableStyle = "TableStyleMedium2")
  } else {
    writeData(wb, sheet, df, headerStyle = header_style)
  }
  if (sheet %in% names(comma_col)) {
    addStyle(
      wb, sheet, comma_style,
      rows = seq_len(nrow(df)) + 1,
      cols = match(comma_col[[sheet]], names(df)),
      gridExpand = TRUE, stack = TRUE
    )
  }
  setColWidths(wb, sheet, cols = seq_along(df), widths = "auto")
})

# Notes sit three columns right of the truncation table to keep them separate
writeData(
  wb, "truncation", notes,
  startCol = ncol(truncation_report) + 3, headerStyle = header_style
)

# Metric value column needs to be a touch wider to show integers properly
setColWidths(wb, "summary", cols = 2, widths = 7)

# Format the review sheet, if one exists
if (!is.null(review) && nrow(review) > 0) {
  # Use fixed widths for some columns so the sheet is consistent between runs
  setColWidths(
    wb, "review",
    cols = match(
      c("Sale Date", "Recording Date", "PIN", "Issue Type", "MyDec Value"),
      names(review)
    ),
    widths = c(14.00, 14.00, 14.33, 12.44, 12.44)
  )
  # Format dates
  addStyle(
    wb, "review", createStyle(numFmt = "yyyy-mm-dd"),
    rows = seq_len(nrow(review)) + 1,
    cols = match(c("Sale Date", "Recording Date"), names(review)),
    gridExpand = TRUE, stack = TRUE
  )
  # Format links
  writeFormula(
    wb, "review",
    x = glue('HYPERLINK("{CLERK_PIN_URL}{review$PIN}", "{review$PIN}")'),
    startCol = match("PIN", names(review)),
    startRow = 2
  )
  addStyle(
    wb, "review",
    createStyle(fontColour = "#0563C1", textDecoration = "underline"),
    rows = seq_len(nrow(review)) + 1, cols = match("PIN", names(review)),
    stack = TRUE
  )
}

saveWorkbook(wb, report_file, overwrite = TRUE)
cat("\nWrote", report_file, "\n")

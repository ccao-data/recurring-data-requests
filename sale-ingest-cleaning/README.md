# Clean MyDec sale files for iasWorld upload

The script in this directory prepares sale files extracted from IDOR's MyDec
service for upload to iasWorld. The script:

1. Reads one or more pipe-delimited `.txt` sale files from `input/`
2. Keeps only `S` (sale) and `A` (additional PIN) records and removes duplicates
3. Optionally compares records to `iasworld.sales`, matching both `S` and `A`
   records on document number and PIN (this behavior is controlled by a flag
   defined at the top of the script). Records already in iasWorld are dropped,
   except `S` records whose sale price, deed type, or sale date differ from
   iasWorld, which are kept and flagged for review. Records with a PIN that
   isn't in iasWorld yet are also kept. Documents that have a PIN in iasWorld
   that MyDec doesn't are flagged for review too
4. Truncates `VARCHAR` fields in `S` records to the maximum length of the
   iasWorld column they map to, so they don't cause errors during upload
   (`A` records aren't changed)
5. Writes a single consolidated sale file plus an Excel report that summarizes
   the deduplication, exclusion, and truncation steps, and lists sales that need
   review

We run this script on demand when our sales ingest stakeholders ask us to,
usually once a month, typically early in the month.

## Project structure

```text
sale-ingest-cleaning/
├── sale-ingest-cleaning.R     # Main script
├── oracle_query.sql           # Query used to generate `metadata/cv_length.csv`
├── input/                     # IDOR MyDec `.txt` sale files (not version controlled)
├── metadata/                  # Field mapping metadata (not version controlled)
│   ├── cv_length.csv
│   └── idor_to_iasworld_field_mapping.xlsx
├── output/                    # Cleaned sale files and reports (not version controlled)
├── renv.lock                  # Pinned R package versions
└── .Rprofile                  # Activates renv when R starts in this directory
```

## Input files

None of the input or metadata files are committed to this repository, so copy
them into the `input/` and `metadata/` directories before you run the script.

### Sale files (`input/`)

Copy the pipe-delimited IDOR MyDec `.txt` extracts from the O Drive to `input/`.
Our stakeholders typically share the O Drive location with us when they request
that we run the script. The script reads every `.txt` file in `input/` and
combines them, so you can include more than one file if necessary.

### Metadata (`metadata/`)

Copy these files from the corresponding O Drive location in the
`recurring-data-requests` directory into `metadata/`:

- `idor_to_iasworld_field_mapping.xlsx`: Maps IDOR record fields to iasWorld
  tables and columns. The script reads the
  `S - PTAX-203, A, B & ADD - test` sheet.
- `cv_length.csv`: Data type and maximum length of each column in the iasWorld
  `CVTRAN` and `CVLEG` tables. If you need to regenerate this file, run
  `oracle_query.sql` against the iasWorld Oracle database and export the
  results as CSV with the columns `ias_table`, `ias_col`, `data_type`, and
  `data_length`.

These metadata files rarely change, so you should only have to copy them once
when you first run the script.

## Installation

Install R dependencies with renv:

```r
renv::restore()
```

You will need access to the CCAO Athena data lake if the
`COMPARE_EXISTING_IAS_SALES` flag is enabled. Make sure
your [AWS
credentials](https://github.com/ccao-data/wiki/blob/master/How-To/Setup-the-AWS-Command-Line-Interface-and-Multi-factor-Authentication.md)
are configured and authenticated before you run the script.

## Usage

From this directory, run:

```bash
Rscript sale-ingest-cleaning.R
```

You can also open the project in RStudio or Positron and source
`sale-ingest-cleaning.R`.

To keep all sales, skip the Athena query, and omit the `review` sheet, set
`COMPARE_EXISTING_IAS_SALES <- FALSE` at the top of the script.

## Output

The script writes two files to `output/`, where `YYYY-MM-DD` is the date
of the run:

- `cleaned_sales_YYYY-MM-DD.txt`: Cleaned, deduplicated, pipe-delimited `S`
  and `A` records in their original order, ready for upload
- `cleaned_sales_YYYY-MM-DD_report.xlsx`: Report to share with stakeholders,
  with three sheets:
  - `summary`: Record counts at each step (e.g. input lines, non-`S`/`A` lines
    dropped, duplicates removed, records already in iasWorld, etc.), broken out
    by `S` and `A` record type, plus counts of truncated records and fields and
    of document numbers that are new, unchanged, changed, or have a stale PIN
  - `truncation`: The number of `S` records that were truncated for each IDOR
    field, with the iasWorld table, column, and max length, along with notes
    explaining expected truncations
  - `review`: Sales already in iasWorld that the sale ingest manager should
    check, with one row per issue, grouped by document number, along with the
    sale and recording dates. The PIN links to the Clerk's document search.
    Only present if the `COMPARE_EXISTING_IAS_SALES` flag is enabled.
    Issue types are:
    - `Changed field`: One row per field (sale price, deed type, or sale date)
      that differs, showing the iasWorld value next to the MyDec value. Since
      these fields are only present on `S` records, this row will only show the
      primary PIN for any multi-PIN sales
    - `Stale PIN in ias`: The declaration is in iasWorld, but iasWorld has a PIN
      that MyDec doesn't. One row for every PIN in the declaration, with a `PIN
      Status` of `ias only` (check whether the PIN should be deleted from the
      sale in iasWorld; this is the only status that requires review),
      `MyDec only` (a new PIN that will be uploaded; for reference only), or
      `MyDec and ias` (for reference only). Declarations that only have new PINs
      are uploaded without being listed

The script also prints the summary and truncation tables to the console, along
with a check confirming that no `A` records changed.

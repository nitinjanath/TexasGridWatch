"""Write dashboard/Texas Grid Watch.twb: a Tableau workbook over the CSVs in dashboard/data.

    .venv/bin/python scripts/make_tableau_workbook.py      # needs: pip install tableauhyperapi

Tableau Public only publishes workbooks whose data are extracts, so each CSV is first
loaded into a Hyper extract (dashboard/extracts/<name>.hyper, table "Extract"."Extract")
and the workbook connects to those files.

Checked by opening it in Tableau Public 2026.3 (no load errors). Tableau validates the XML
strictly: no <simple-id>, dashboards need <datasources> and <devicelayouts>, and windows
need <cards> or <viewpoints>.

Sheets: forecast vs actual (2023-2026, year filter), average error by type of day,
80% range coverage, stress-chance calibration, plus a dashboard that puts them together
with the required disclaimer. Open the file in Tableau Public, check it, then
File > Save to Tableau Public. Rerun this script after re-exporting the CSVs only if the
columns change; otherwise just refresh the data in Tableau.
"""
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr

from tableauhyperapi import (Connection, CreateMode, HyperProcess, SqlType, TableDefinition,
                             TableName, Telemetry, escape_string_literal)

REPO = Path(__file__).resolve().parent.parent
DATA_DIR = REPO / "dashboard" / "data"
EXTRACT_DIR = REPO / "dashboard" / "extracts"
OUT = REPO / "dashboard" / "Texas Grid Watch.twb"

HYPER_TYPES = {"string": SqlType.text(), "integer": SqlType.big_int(), "real": SqlType.double(),
               "date": SqlType.date(), "boolean": SqlType.bool()}

# Tableau remote-type codes.
REMOTE = {"string": 129, "integer": 20, "real": 5, "date": 133, "boolean": 11}

# name -> (file, [(column, datatype, role)])
SOURCES = {
    "history": ("history_long_2023_2026.csv", [
        ("date", "date", "dimension"), ("year", "integer", "dimension"),
        ("series", "string", "dimension"), ("peak_mw", "integer", "measure")]),
    "accuracy": ("accuracy_summary.csv", [
        ("period", "string", "dimension"), ("group", "string", "dimension"),
        ("forecast", "string", "dimension"), ("days", "integer", "measure"),
        ("mae_mw", "integer", "measure"), ("bias_mw", "integer", "measure")]),
    "coverage": ("range_coverage.csv", [
        ("period", "string", "dimension"), ("group", "string", "dimension"),
        ("days", "integer", "measure"), ("coverage_pct", "real", "measure"),
        ("below_pct", "real", "measure"), ("above_pct", "real", "measure"),
        ("avg_width_mw", "integer", "measure")]),
    "reliability": ("stress_reliability.csv", [
        ("bin", "string", "dimension"), ("days", "integer", "measure"),
        ("mean_predicted_pct", "real", "measure"), ("observed_pct", "real", "measure"),
        ("stress_days", "integer", "measure")]),
}

DISCLAIMER = ("Independent student project, not affiliated with ERCOT. Forecasts are estimates and "
              "must not be used for emergency or safety decisions. Data: U.S. EIA Hourly Electric Grid "
              "Monitor, ERCOT public price archives, Open-Meteo (CC BY 4.0). "
              "Code: github.com/nitinjanath/TexasGridWatch")


def ds_name(key):
    return f"federated.gw_{key}"


def col_type(datatype, role):
    if role == "measure":
        return "quantitative"
    return "ordinal" if datatype in ("integer", "date") else "nominal"


def build_extracts():
    """Load every CSV into its own Hyper extract file."""
    EXTRACT_DIR.mkdir(parents=True, exist_ok=True)
    with HyperProcess(telemetry=Telemetry.DO_NOT_SEND_USAGE_DATA_TO_TABLEAU) as hyper:
        for key, (fname, cols) in SOURCES.items():
            table = TableDefinition(TableName("Extract", "Extract"),
                                    [TableDefinition.Column(c, HYPER_TYPES[dt]) for c, dt, _ in cols])
            with Connection(hyper.endpoint, str(EXTRACT_DIR / f"{key}.hyper"), CreateMode.CREATE_AND_REPLACE) as conn:
                conn.catalog.create_schema("Extract")
                conn.catalog.create_table(table)
                n = conn.execute_command(
                    f"COPY {table.table_name} FROM {escape_string_literal(str(DATA_DIR / fname))} "
                    "WITH (format csv, header true, NULL '')")
            print(f"  extract {key}.hyper: {n} rows")


def datasource_xml(key):
    fname, cols = SOURCES[key]
    conn = f"hyper.gw_{key}"
    meta = "\n".join(f"""          <metadata-record class='column'>
            <remote-name>{c}</remote-name>
            <remote-type>{REMOTE[dt]}</remote-type>
            <local-name>[{c}]</local-name>
            <parent-name>[Extract]</parent-name>
            <remote-alias>{c}</remote-alias>
            <ordinal>{i}</ordinal>
            <family>{fname}</family>
            <local-type>{dt}</local-type>
            <aggregation>{'Sum' if role == 'measure' else ('Year' if dt == 'date' else 'Count')}</aggregation>
            <contains-null>true</contains-null>
          </metadata-record>""" for i, (c, dt, role) in enumerate(cols))
    col_defs = "\n".join(
        f"      <column datatype='{dt}' name='[{c}]' role='{role}' type='{col_type(dt, role)}' />"
        for c, dt, role in cols)
    dbname = quoteattr(str(EXTRACT_DIR / f"{key}.hyper"))
    return f"""    <datasource caption='{key}' inline='true' name='{ds_name(key)}' version='18.1'>
      <connection class='federated'>
        <named-connections>
          <named-connection caption='{key}' name='{conn}'>
            <connection authentication='auth-none' author-locale='en_US' class='hyper' dbname={dbname} default-settings='yes' port='' sslmode='' username='tableau_internal_user' />
          </named-connection>
        </named-connections>
        <relation connection='{conn}' name='Extract' table='[Extract].[Extract]' type='table' />
        <metadata-records>
{meta}
        </metadata-records>
      </connection>
      <aliases enabled='yes' />
{col_defs}
    </datasource>"""


def dep_xml(key, instances):
    """instances: list of (column, derivation, prefix, suffix)."""
    _, cols = SOURCES[key]
    used = {c for c, *_ in instances}
    col_defs = "\n".join(
        f"            <column datatype='{dt}' name='[{c}]' role='{role}' type='{col_type(dt, role)}' />"
        for c, dt, role in cols if c in used)
    inst = "\n".join(
        f"            <column-instance column='[{c}]' derivation='{der}' name='[{pre}:{c}:{suf}]' pivot='key' "
        f"type='{ {'qk': 'quantitative', 'nk': 'nominal', 'ok': 'ordinal'}[suf] }' />"
        for c, der, pre, suf in instances)
    return f"""          <datasource-dependencies datasource='{ds_name(key)}'>
{col_defs}
{inst}
          </datasource-dependencies>"""


def ref(key, pre, col, suf):
    return f"[{ds_name(key)}].[{pre}:{col}:{suf}]"


def worksheet(name, key, instances, rows, cols, mark, encodings="", filters="", title=""):
    enc = f"\n          <encodings>\n{encodings}\n          </encodings>" if encodings else ""
    ttl = (f"\n      <layout-options>\n        <title>\n          <formatted-text>\n"
           f"            <run>{escape(title)}</run>\n          </formatted-text>\n        </title>\n"
           f"      </layout-options>") if title else ""
    return f"""    <worksheet name={quoteattr(name)}>{ttl}
      <table>
        <view>
          <datasources>
            <datasource caption='{key}' name='{ds_name(key)}' />
          </datasources>
{dep_xml(key, instances)}
{filters}
          <aggregation value='true' />
        </view>
        <style />
        <panes>
          <pane selection-relaxation-option='selection-relaxation-allow'>
            <view>
              <breakdown value='auto' />
            </view>
            <mark class='{mark}' />{enc}
          </pane>
        </panes>
        <rows>{rows}</rows>
        <cols>{cols}</cols>
      </table>
    </worksheet>"""


def member_filter(key, col, suf, member):
    c = ref(key, "none", col, suf)
    return f"""          <filter class='categorical' column='{c}'>
            <groupfilter function='member' level='[none:{col}:{suf}]' member={quoteattr(member)} user:ui-domain='database' user:ui-enumeration='inclusive' user:ui-marker='enumerate' />
          </filter>
          <slices>
            <column>{c}</column>
          </slices>"""


H = "history"
history_ws = worksheet(
    "Forecast vs actual", H,
    [("date", "Day", "tdy", "qk"), ("peak_mw", "Sum", "sum", "qk"),
     ("series", "None", "none", "nk"), ("year", "None", "none", "ok")],
    rows=ref(H, "sum", "peak_mw", "qk"), cols=ref(H, "tdy", "date", "qk"), mark="Line",
    encodings=f"            <color column='{ref(H, 'none', 'series', 'nk')}' />",
    filters=member_filter(H, "year", "ok", "2026"),  # integer member: unquoted
    title="Daily ERCOT peak (MW): actual vs Grid Watch vs ERCOT, with Grid Watch 80% range")

A = "accuracy"
accuracy_ws = worksheet(
    "Average error by type of day", A,
    [("group", "None", "none", "nk"), ("forecast", "None", "none", "nk"),
     ("mae_mw", "Sum", "sum", "qk"), ("period", "None", "none", "nk")],
    rows=f"({ref(A, 'none', 'group', 'nk')} / {ref(A, 'none', 'forecast', 'nk')})",
    cols=ref(A, "sum", "mae_mw", "qk"), mark="Bar",
    encodings=(f"            <color column='{ref(A, 'none', 'forecast', 'nk')}' />\n"
               f"            <text column='{ref(A, 'sum', 'mae_mw', 'qk')}' />"),
    filters=member_filter(A, "period", "nk", '"2026 holdout"'),  # string member: quoted
    title="Average daily peak error (MW), shorter is better")

C = "coverage"
coverage_ws = worksheet(
    "80% range coverage", C,
    [("group", "None", "none", "nk"), ("period", "None", "none", "nk"), ("coverage_pct", "Sum", "sum", "qk")],
    rows=ref(C, "none", "group", "nk"), cols=ref(C, "sum", "coverage_pct", "qk"), mark="Circle",
    encodings=(f"            <color column='{ref(C, 'none', 'period', 'nk')}' />\n"
               f"            <text column='{ref(C, 'sum', 'coverage_pct', 'qk')}' />"),
    title="Share of days inside the 80% range (target 77% to 83%)")

R = "reliability"
reliability_ws = worksheet(
    "Stress chance calibration", R,
    [("bin", "None", "none", "nk"), ("mean_predicted_pct", "Sum", "sum", "qk"),
     ("observed_pct", "Sum", "sum", "qk"), ("days", "Sum", "sum", "qk")],
    rows=ref(R, "sum", "observed_pct", "qk"), cols=ref(R, "sum", "mean_predicted_pct", "qk"), mark="Circle",
    encodings=(f"            <size column='{ref(R, 'sum', 'days', 'qk')}' />\n"
               f"            <lod column='{ref(R, 'none', 'bin', 'nk')}' />"),
    title="Predicted stress chance (%) vs share of days actually stressed (%)")

SHEETS = ["Forecast vs actual", "Average error by type of day", "80% range coverage", "Stress chance calibration"]


def text_zone(zid, y, h, runs):
    body = "".join(f"<run{(' bold=' + quoteattr('true')) if b else ''} fontsize='{s}'>{escape(t)}</run>" for t, s, b in runs)
    return (f"          <zone h='{h}' id='{zid}' type-v2='text' w='98000' x='1000' y='{y}'>\n"
            f"            <formatted-text>{body}</formatted-text>\n          </zone>")


def sheet_zone(zid, name, x, y, w, h):
    return f"          <zone h='{h}' id='{zid}' name={quoteattr(name)} w='{w}' x='{x}' y='{y}' />"


dashboard = f"""  <dashboards>
    <dashboard name='Texas Grid Watch'>
      <style />
      <size maxheight='1500' maxwidth='1200' minheight='1500' minwidth='1200' sizing-mode='fixed' />
      <datasources>
{chr(10).join(f"        <datasource caption='{k}' name='{ds_name(k)}' />" for k in SOURCES)}
      </datasources>
      <zones>
        <zone h='100000' id='1' type-v2='layout-basic' w='100000' x='0' y='0'>
{text_zone(2, 1000, 6000, [("Texas Grid Watch", 22, True), (chr(10) + "Day-ahead ERCOT peak demand forecasts, honest ranges and grid-stress risk. Every forecast shown is out of sample.", 11, False)])}
{sheet_zone(3, SHEETS[0], 1000, 7000, 98000, 33000)}
{sheet_zone(4, SHEETS[1], 1000, 40000, 98000, 25000)}
{sheet_zone(5, SHEETS[2], 1000, 65000, 48500, 27000)}
{sheet_zone(6, SHEETS[3], 50500, 65000, 48500, 27000)}
{text_zone(7, 92000, 7000, [(DISCLAIMER, 9, False)])}
        </zone>
      </zones>
      <devicelayouts>
        <devicelayout name='Tablet'>
          <size sizing-mode='automatic' />
        </devicelayout>
      </devicelayouts>
    </dashboard>
  </dashboards>"""

ws_window = """    <window class='worksheet' name={name}>
      <cards>
        <edge name='left'>
          <strip size='160'>
            <card type='pages' />
            <card type='filters' />
            <card type='marks' />
          </strip>
        </edge>
        <edge name='top'>
          <strip size='2147483647'>
            <card type='columns' />
          </strip>
          <strip size='2147483647'>
            <card type='rows' />
          </strip>
          <strip size='31'>
            <card type='title' />
          </strip>
        </edge>
      </cards>
    </window>"""
viewpoints = "\n".join(f"        <viewpoint name={quoteattr(s)}>\n          <zoom type='entire-view' />\n        </viewpoint>"
                        for s in SHEETS)
windows = "\n".join(ws_window.format(name=quoteattr(s)) for s in SHEETS)
windows += f"""
    <window class='dashboard' maximized='true' name='Texas Grid Watch'>
      <viewpoints>
{viewpoints}
      </viewpoints>
      <active id='-1' />
      <device-preview>
        <device is-portrait='true' name='Generic Phone' type='Phone' />
      </device-preview>
    </window>"""

xml = f"""<?xml version='1.0' encoding='utf-8' ?>
<workbook original-version='18.1' source-build='2026.3.0' source-platform='mac' version='18.1' xmlns:user='http://www.tableausoftware.com/xml/user'>
  <preferences>
    <preference name='ui.encoding.shelf.height' value='24' />
    <preference name='ui.shelf.height' value='26' />
  </preferences>
  <datasources>
{chr(10).join(datasource_xml(k) for k in SOURCES)}
  </datasources>
  <worksheets>
{history_ws}
{accuracy_ws}
{coverage_ws}
{reliability_ws}
  </worksheets>
{dashboard}
  <windows source-height='30'>
{windows}
  </windows>
</workbook>
"""

missing = [f for f, _ in SOURCES.values() if not (DATA_DIR / f).exists()]
if missing:
    raise SystemExit(f"missing data files (run Rscript models/R/05_export_tableau.R): {missing}")
build_extracts()
OUT.write_text(xml, encoding="utf-8")
print(f"wrote {OUT.relative_to(REPO)} ({len(xml):,} bytes), data from {DATA_DIR}")

"""Local-only fixtures for GrafLens simulator checks. No live credentials or data."""
import json
import math
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

DS = {"uid": "preview-prometheus", "type": "prometheus"}

def panel(id, title, kind="timeseries", expr="temperature", unit="fahrenheit", width=12):
    defaults = {"unit": unit, "color": {"mode": "palette-classic" if kind == "timeseries" else "thresholds"}}
    if kind == "gauge":
        defaults.update(min=0, max=100, thresholds={"mode": "absolute", "steps": [{"value": None, "color": "blue"}, {"value": 80, "color": "orange"}]})
    return {"id": id, "title": title, "type": kind, "gridPos": {"w": width, "h": 8},
            "fieldConfig": {"defaults": defaults}, "targets": [{"refId": "A", "expr": expr, "datasource": DS}],
            "options": {"reduceOptions": {"calcs": ["lastNotNull"]}}}

PANELS = [
    panel(1, "Temperature", "stat"),
    panel(2, "Humidity", "stat", "humidity", "percent"),
    panel(3, "Capacity", "gauge", "capacity", "percent"),
    {"id": 10, "title": "Environment", "type": "row", "panels": []},
    panel(4, "Temperature over time", expr="temperature_pair"),
    panel(5, "Humidity over time", expr="humidity", unit="percent"),
    panel(6, "Readings with a collection gap", expr="with_gap"),
    {"id": 7, "type": "table", "title": "Device details", "gridPos": {"w": 24, "h": 8}},
]

PANELS = [PANELS[4], *PANELS[:4], *PANELS[5:]]

def native_panels():
    state = panel(11, "Availability", "state-timeline", "fixture_state", "none", 24)
    state["options"] = {"mergeValues": True}
    state["targets"][0]["legendFormat"] = "Monitor"
    state["fieldConfig"]["defaults"] = {"mappings": [{"type": "value", "options": {
        "0": {"text": "Offline", "color": "red"}, "1": {"text": "Online", "color": "green"}
    }}]}
    gauge = panel(12, "Port utilization", "bargauge", "fixture_ports", "percentunit", 24)
    gauge["targets"][0].update(instant=True, range=False, legendFormat="{{port}}")
    gauge["options"].update(displayMode="basic", orientation="horizontal", namePlacement="left",
                            minVizHeight=18, text={"valueSize": 14})
    gauge["fieldConfig"]["defaults"].update(
        min=0, max=1, decimals=3, noValue="No sample",
        thresholds={"mode": "absolute", "steps": [{"value": None, "color": "blue"}, {"value": 0.8, "color": "orange"}]},
        mappings=[{"type": "range", "options": {"from": 1e-18, "to": 0.000009999999, "result": {"text": "<0.001%"}}}])
    gauge["fieldConfig"]["overrides"] = [{"matcher": {"id": "byName", "options": "Port 1"},
                                           "properties": [{"id": "displayName", "value": "Studio uplink"}]}]
    table = panel(13, "Readings", "table", "fixture_table", "none", 24)
    table["targets"][0].update(instant=True, range=False, format="table", legendFormat="{{sensor}}")
    table["fieldConfig"]["defaults"] = {"noValue": "No reading"}
    table["options"] = {"showHeader": True}
    table["transformations"] = [{"id": "organize", "options": {
        "excludeByName": {"Time": True}, "renameByName": {"sensor": "Sensor", "Value": "Count"}
    }}]
    chart = panel(14, "Daily readings", "barchart", "fixture_matrix", "none", 24)
    chart["targets"][0].update(instant=True, range=False, format="table")
    chart["options"] = {"stacking": "normal"}
    chart["fieldConfig"]["defaults"] = {"min": 0}
    chart["transformations"] = [{"id": "groupingToMatrix", "options": {
        "rowField": "day", "columnField": "sensor", "valueField": "Value", "emptyValue": "zero"
    }}]
    note = {"id": 15, "type": "text", "title": "Notes", "options": {
        "mode": "markdown", "content": "**Daily summary** · [View details](/d/detail?from=${__from}&to=${__to})"
    }}
    reading = panel(17, "Current capacity", "stat", "capacity", "percent")
    reading["options"].update(colorMode="background", graphMode="area")
    reading["fieldConfig"]["defaults"]["thresholds"] = {"mode": "absolute", "steps": [
        {"value": None, "color": "#204870"}, {"value": 80, "color": "#F8B935"}
    ]}
    status = panel(18, "Sensor status", "stat", "fixture_sensor_status", "none", 24)
    status["targets"][0].update(instant=True, range=False, legendFormat="{{sensor}}")
    status["options"].update(colorMode="background_solid", graphMode="none", textMode="value_and_name")
    status["fieldConfig"]["defaults"].update(noValue="No sample", mappings=[
        {"type": "value", "options": {"0": {"text": "Offline", "color": "#F8B935"}}},
    ])
    return [reading, gauge, state, table, chart, note, status]


class Handler(BaseHTTPRequestHandler):
    def send(self, value, status=200, content_type="application/json"):
        data = json.dumps(value).encode() if content_type == "application/json" else value.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlparse(self.path)
        path = url.path
        if path == "/api/health": self.send({"database": "ok", "version": "12.0.0"})
        elif path == "/api/search":
            dashboards = [{"id": 1, "uid": "preview", "title": "Environment overview", "folderTitle": "Monitoring", "tags": ["environment", "preview"]}]
            if "--native-panels" in sys.argv:
                dashboards.append({"id": 2, "uid": "preview-native-only", "title": "Native-only preview"})
            self.send(dashboards)
        elif path.startswith("/api/dashboards/uid/"):
            uid = path.rsplit("/", 1)[-1]
            panels = PANELS
            if uid == "preview-native-only":
                panels = native_panels() + [{"id": 16, "type": "geomap", "title": "Site map"}]
            self.send({"dashboard": {"id": 1, "uid": uid, "title": "Environment overview", "description": "A clear view of your environment. Illustrative simulator data.", "version": 7, "schemaVersion": 39, "panels": panels, "time": {"from": "now-6h", "to": "now"}, "annotations": {"list": []}}, "meta": {"folderTitle": "Monitoring", "folderUid": "monitoring"}})
        elif path == "/api/datasources": self.send([{"id":1,"uid":DS["uid"],"type":"prometheus","name":"Preview metrics","isDefault":True}])
        elif path.endswith("/alerts"): self.send({"data":{"alerts":[]},"status":"success"})
        elif path.endswith("/rules"): self.send({"data":{"groups":[{"name":"Environment", "rules":[{"name":"High temperature","state":"inactive","health":"ok"}]}]},"status":"success"})
        elif path == "/api/annotations":
            now=int(time.time()*1000)
            self.send([{"id":1,"panelId":4,"time":now-7200000,"text":"Window opened"}, {"id":2,"panelId":4,"time":now-3600000,"timeEnd":now-1800000,"text":"Calibration"}])
        elif path.startswith("/d-solo/"):
            q=parse_qs(url.query);dark=q.get("theme",["light"])[0]=="dark"
            self.send(f'''<html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><body style="background:{'#1c1c1e' if dark else '#fff'};color:{'#eee' if dark else '#222'};font:16px -apple-system;padding:16px"><h3>Device details</h3><p>Fixture · {q.get('from',[''])[0]} · {q.get('theme',[''])[0]}</p><table style="width:100%;line-height:2.5;text-align:left"><tr><th>Device</th><th>Room</th><th>State</th></tr><tr><td>Sensor A</td><td>Office</td><td>Online</td></tr><tr><td>Sensor B</td><td>Studio</td><td>Online</td></tr></table></body></html>''',content_type="text/html")
        else: self.send({"message":"Not found"},404)

    def do_POST(self):
        body=json.loads(self.rfile.read(int(self.headers.get("Content-Length",0))))
        if self.path != "/api/ds/query":
            self.send({"message":"Fixture server does not accept writes"},405);return
        start,end=int(body["from"]),int(body["to"])
        results={}
        for q in body["queries"]:
            expr=q["expr"]; ts=[start+(end-start)*i//72 for i in range(73)]
            if expr == "fixture_sensor_status":
                assert q["instant"] and not q["range"]
                frames = []
                for sensor, value in [("Office", 0), ("Studio", None)]:
                    fields = [{"name": "Time", "type": "time"},
                              {"name": "Value", "type": "number", "labels": {"sensor": sensor}}]
                    frames.append({"schema": {"fields": fields}, "data": {"values": [[end], [value]]}})
                results[q["refId"]] = {"frames": frames}
                continue
            if expr == "fixture_ports":
                assert q["instant"] and not q["range"]
                frames = []
                for port, value in enumerate([0.85, 0.000002, 0, None], start=1):
                    fields = [{"name": "Time", "type": "time"},
                              {"name": "Value", "type": "number", "labels": {"port": f"Port {port}"}}]
                    frames.append({"schema": {"fields": fields}, "data": {"values": [[end], [value]]}})
                results[q["refId"]] = {"frames": frames}
                continue
            if expr in ("fixture_table", "fixture_matrix"):
                assert q["format"] == "table" and q["instant"] and not q["range"]
                fields = [{"name": "Time", "type": "time"}, {"name": "sensor", "type": "string"},
                          {"name": "Value", "type": "number"}]
                columns = [[end] * 4, ["Office", "Studio"] * 2, [5, 2, 4, 6]]
                if expr == "fixture_matrix":
                    fields.append({"name": "day", "type": "string"})
                    columns.append(["Mon", "Mon", "Tue", "Tue"])
                results[q["refId"]] = {"frames": [{"schema": {"fields": fields}, "data": {"values": columns}}]}
                continue
            if expr == "fixture_state":
                fields = [{"name": "Time", "type": "time", "config": {"interval": (end-start)//72}},
                          {"name": "Value", "type": "number"}]
                values = [1] * 35 + [0] * 8 + [None] * 3 + [1] * 27
                results[q["refId"]] = {"frames": [{"schema": {"fields": fields}, "data": {"values": [ts, values]}}]}
                continue
            frames=[]
            for sensor in range(2 if expr == "temperature_pair" else 1):
                vals=[]
                for i in range(73):
                    v=62-i*.19+math.sin(i*.3)*1.4+sensor*2
                    if expr == "humidity": v=40+i*.085+math.sin(i*.2)*1.4
                    if expr == "capacity": v=65+math.sin(i*.2)*5
                    if expr == "with_gap" and 25<=i<=35:v=None
                    vals.append(v)
                frames.append({"schema":{"fields":[{"name":"Time","type":"time"},{"name":"Sensor A" if sensor==0 else "Sensor B","type":"number","labels":{"sensor":str(sensor)}}]},"data":{"values":[ts,vals]}})
            results[q["refId"]]={"frames":frames}
        self.send({"results":results})

if __name__ == "__main__":
    if "--native-panels" in sys.argv:
        PANELS = native_panels()
    print("GrafLens fixture server: http://127.0.0.1:18764",flush=True)
    ThreadingHTTPServer(("127.0.0.1",18764),Handler).serve_forever()

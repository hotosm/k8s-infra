# Runs INSIDE the moto pod (it has boto3): kubectl exec -i deploy/moto -- python - CMD ARGS < moto-client.py
# Talks only to localhost:5000 with fake credentials.
#   init                      create the zones this lab uses (public)
#   dump                      every record of every zone, sorted, one per line
#   put ZONE NAME TYPE TTL V  upsert a plain record (TXT values are quoted for you)
#   alias ZONE NAME TYPE ELB  upsert an ALIAS to a fake classic ELB name (us-east-1)
#   del ZONE NAME TYPE        delete one record set (any values). NOTE: moto 5.1.22 then refuses to CREATE that name+type again
#                             ("already exists"), so the lab uses drop instead.
#   drop ZONE HOST [TYPES]    remove HOST's records (A, AAAA, and its cname-/aaaa-/a- TXT records; TYPES = comma list, default A,AAAA,TXT)
#                             by rebuilding the zone without them: delete the zone, create it again, upsert everything else
import sys, boto3
r = boto3.client("route53", endpoint_url="http://localhost:5000", region_name="us-east-1",
                 aws_access_key_id="test", aws_secret_access_key="test")
ZONES = ["hotosm.org", "k8s-prod.hotosm.org", "login.hotosm.org"]
def zones():
    return {z["Name"].rstrip("."): z["Id"].split("/")[-1] for z in r.list_hosted_zones()["HostedZones"]}
def rrsets(zid):
    out, kw = [], {}
    while True:
        p = r.list_resource_record_sets(HostedZoneId=zid, **kw)
        out += p["ResourceRecordSets"]
        if not p["IsTruncated"]: return out
        kw = dict(StartRecordName=p["NextRecordName"], StartRecordType=p["NextRecordType"])
def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == "init":
        have = zones()
        for n in ZONES:
            if n not in have:
                r.create_hosted_zone(Name=n, CallerReference="lab-" + n, HostedZoneConfig={"PrivateZone": False, "Comment": "lab zone"})
        print(*sorted(zones()))
    elif cmd == "dump":
        for zn, zid in sorted(zones().items()):
            lines = []
            for s in rrsets(zid):
                if s["Type"] in ("NS", "SOA"): continue
                name = s["Name"].rstrip(".").replace("\\052", "*")
                if "AliasTarget" in s:
                    t = s["AliasTarget"]
                    v = "ALIAS %s [%s] eval=%s" % (t["DNSName"].rstrip("."), t["HostedZoneId"], str(t["EvaluateTargetHealth"]).lower())
                    ttl = "-"
                else:
                    v = " | ".join(x["Value"] for x in s["ResourceRecords"]); ttl = s.get("TTL")
                lines.append("%-22s %-34s %-5s ttl=%-4s %s" % (zn, name, s["Type"], ttl, v))
            print("\n".join(sorted(lines)))
    elif cmd == "drop":
        import uuid
        zn, host = a[0], a[1]
        types = set((a[2] if len(a) > 2 else "A,AAAA,TXT").split(","))
        zid = zones()[zn]
        rs = [x for x in rrsets(zid) if x["Type"] not in ("NS", "SOA")]
        names = {host, "cname-" + host, "aaaa-" + host, "a-" + host}
        keep = [x for x in rs if not (x["Name"].rstrip(".") in names and x["Type"] in types)]
        if len(keep) == len(rs): print("drop: nothing to drop for", host); return
        for x in rs:
            r.change_resource_record_sets(HostedZoneId=zid, ChangeBatch={"Changes": [{"Action": "DELETE", "ResourceRecordSet": x}]})
        r.delete_hosted_zone(Id=zid)
        r.create_hosted_zone(Name=zn, CallerReference=str(uuid.uuid4()), HostedZoneConfig={"PrivateZone": False, "Comment": "lab zone"})
        zid = zones()[zn]
        for x in keep:
            r.change_resource_record_sets(HostedZoneId=zid, ChangeBatch={"Changes": [{"Action": "UPSERT", "ResourceRecordSet": x}]})
        print("drop ok", host, "removed", len(rs) - len(keep), "records")
    elif cmd == "alias":
        zid = zones()[a[0]]
        rs = dict(Name=a[1], Type=a[2], AliasTarget=dict(HostedZoneId="Z35SXDOTRQ7X7K", DNSName=a[3], EvaluateTargetHealth=True))
        r.change_resource_record_sets(HostedZoneId=zid, ChangeBatch={"Changes": [{"Action": "UPSERT", "ResourceRecordSet": rs}]})
        print("alias ok", a[1], a[2])
    elif cmd in ("put", "del"):
        zid = zones()[a[0]]
        if cmd == "put":
            vals = [('"%s"' % a[4]) if a[2] == "TXT" else a[4]]
            rs = dict(Name=a[1], Type=a[2], TTL=int(a[3]), ResourceRecords=[{"Value": v} for v in vals])
        else:
            rs = next(s for s in rrsets(zid) if s["Name"].rstrip(".") == a[1] and s["Type"] == a[2])
        r.change_resource_record_sets(HostedZoneId=zid, ChangeBatch={"Changes": [
            {"Action": "UPSERT" if cmd == "put" else "DELETE", "ResourceRecordSet": rs}]})
        print(cmd, "ok", a[1], a[2])
main()

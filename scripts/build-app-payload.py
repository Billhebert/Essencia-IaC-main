#!/usr/bin/env python3
"""Generate compact user data and Swarm assets in 04-cluster.yml."""

from __future__ import annotations

import base64
import gzip
import io
import re
import tarfile
import textwrap
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "04-cluster.yml"
ASSETS = (
    "cluster-bootstrap.sh",
    "app-bootstrap.sh",
    "app-compose.yml",
    "rabbitmq.conf",
    "grafana/grafana.ini",
    "grafana/provisioning/datasources/studio-gold.yml",
    "grafana/provisioning/dashboards/provider.yml",
    "grafana/dashboards/studio-essencia-gold.json",
)
PAYLOAD_PATTERN = re.compile(r"(?m)^(\s+AppPayload: )'([^']+)'\s*$")


def make_archive() -> bytes:
    buffer = io.BytesIO()
    with gzip.GzipFile(fileobj=buffer, mode="wb", compresslevel=9, mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for asset in ASSETS:
                source = ROOT / "scripts" / asset if asset in {"cluster-bootstrap.sh", "app-bootstrap.sh", "app-compose.yml"} else ROOT / asset
                contents = source.read_bytes()
                entry = tarfile.TarInfo(asset)
                entry.size = len(contents)
                entry.mtime = 0
                archive.addfile(entry, io.BytesIO(contents))
    return buffer.getvalue()


def main() -> None:
    template = TEMPLATE.read_text(encoding="utf-8")
    payload_match = PAYLOAD_PATTERN.search(template)
    if not payload_match:
        raise ValueError("AppPayload not found in CloudFormation template")

    archive = make_archive()
    encoded_payload = base64.b64encode(archive).decode("ascii")
    user_data_match = re.search(
        r"(?ms)^        UserData:\s*\n          Fn::Base64: !Sub\s*\n            - \|\s*\n(?P<script>.*?)(?=^            - Manager1PrivateIp:)",
        template,
    )
    if not user_data_match:
        raise ValueError("Could not locate CloudFormation UserData script")
    user_data_script = textwrap.dedent(user_data_match.group("script")).strip("\n") + "\n"
    # Render maximum parameter lengths to check EC2's 16 KiB raw user-data limit.
    user_data_script = user_data_script.replace("${AppPayload}", encoded_payload)
    user_data_script = user_data_script.replace("${Manager1PrivateIp}", "255.255.255.255")
    user_data_script = user_data_script.replace("${Manager2PrivateIp}", "255.255.255.255")
    user_data_script = user_data_script.replace("${Manager3PrivateIp}", "255.255.255.255")
    user_data_script = user_data_script.replace("${PublicHost}", "255.255.255.255")
    user_data_script = user_data_script.replace("${AWS::Region}", "us-west-2")
    user_data_script = user_data_script.replace("${GoldBucketName}", "x" * 63)
    user_data_script = user_data_script.replace("${AppRuntimeSecretArn}", "arn:aws:secretsmanager:us-west-2:123456789012:secret:" + "x" * 204)
    user_data_script = user_data_script.replace("${ComprovantesBucket}", "x" * 63)
    user_data_script = user_data_script.replace("${WorkerCount}", "20")
    user_data_bytes = len(user_data_script.encode("utf-8"))
    if user_data_bytes > 16 * 1024:
        raise ValueError(f"Estimated raw UserData is {user_data_bytes} bytes; maximum is 16384")

    updated = template[: payload_match.start(2)] + encoded_payload + template[payload_match.end(2) :]
    TEMPLATE.write_text(updated, encoding="utf-8", newline="\n")
    print(
        f"AppPayload regenerado: {len(archive)} bytes TAR.GZ, {len(encoded_payload)} caracteres base64; "
        f"UserData bruto estimado (valores de referencia): {user_data_bytes}/16384 bytes"
    )


if __name__ == "__main__":
    main()

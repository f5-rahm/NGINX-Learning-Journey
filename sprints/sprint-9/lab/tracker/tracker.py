"""Copperline's vehicle tracker: a small gRPC service for the Sprint 9 lab.

Compiles tracker.proto at start (grpcio-tools), serves copperline.tracker.v1.Tracker,
gRPC health (grpc.health.v1) and server reflection, so grpcurl needs no .proto file.
Env: VERSION, POD_NAME, PORT (default 50051).
"""
import os, sys, time, random, tempfile, importlib
from concurrent import futures
from grpc_tools import protoc
import grpc
from grpc_health.v1 import health, health_pb2, health_pb2_grpc
from grpc_reflection.v1alpha import reflection

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = tempfile.mkdtemp()
if protoc.main(["protoc", f"-I{HERE}", f"--python_out={OUT}", f"--grpc_python_out={OUT}", "tracker.proto"]) != 0:
    sys.exit("protoc failed")
sys.path.insert(0, OUT)
pb = importlib.import_module("tracker_pb2")
pbg = importlib.import_module("tracker_pb2_grpc")

VERSION = os.environ.get("VERSION", "v1")
POD = os.environ.get("POD_NAME", os.uname().nodename)
SHOW = ("x-canary", "authorization", "x-forwarded-for", "x-real-ip", ":authority", "x-user")


def position(req, ctx):
    rnd = random.Random(f"{req.vehicle}{time.time() // 1}")
    md = {k: v for k, v in ctx.invocation_metadata() if k in SHOW}
    return pb.Position(vehicle=req.vehicle or "bus-42", lat=round(45.52 + rnd.uniform(-0.05, 0.05), 5),
                       lon=round(-122.67 + rnd.uniform(-0.05, 0.05), 5), version=VERSION, pod=POD, metadata=md)


class Tracker(pbg.TrackerServicer):
    def Locate(self, req, ctx):
        return position(req, ctx)

    def Follow(self, req, ctx):
        for _ in range(req.updates or 5):
            yield position(req, ctx)
            time.sleep(1)


def main():
    server = grpc.server(futures.ThreadPoolExecutor(max_workers=32))
    pbg.add_TrackerServicer_to_server(Tracker(), server)
    hs = health.HealthServicer()
    health_pb2_grpc.add_HealthServicer_to_server(hs, server)
    for svc in ("", "copperline.tracker.v1.Tracker"):
        hs.set(svc, health_pb2.HealthCheckResponse.SERVING)
    reflection.enable_server_reflection((pb.DESCRIPTOR.services_by_name["Tracker"].full_name,
                                         health_pb2.DESCRIPTOR.services_by_name["Health"].full_name,
                                         reflection.SERVICE_NAME), server)
    port = os.environ.get("PORT", "50051")
    server.add_insecure_port(f"[::]:{port}")
    server.start()
    print(f"tracker {VERSION} ({POD}) serving gRPC on :{port}", flush=True)
    server.wait_for_termination()


if __name__ == "__main__":
    main()

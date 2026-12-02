package main

import (
	"context"
	"flag"
	"log"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/container-storage-interface/spec/lib/go/csi"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
)

func envInt64(key string, def int64) int64 {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return def
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		log.Printf("warn: invalid int64 for %s=%q: %v", key, v, err)
		return def
	}
	return n
}

func envBoolPtr(key string) *bool {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return nil
	}
	b, err := strconv.ParseBool(v)
	if err != nil {
		log.Printf("warn: invalid bool for %s=%q: %v", key, v, err)
		return nil
	}
	return &b
}

// ============================================================================
// Mode 1: Transparent CSI gRPC proxy wrapping upstream csi-driver-host-path
// ============================================================================

type csiProxy struct {
	csi.UnimplementedIdentityServer
	csi.UnimplementedControllerServer
	csi.UnimplementedNodeServer

	idClient   csi.IdentityClient
	ctrlClient csi.ControllerClient
	nodeClient csi.NodeClient
}

func (p *csiProxy) GetPluginInfo(ctx context.Context, req *csi.GetPluginInfoRequest) (*csi.GetPluginInfoResponse, error) {
	return p.idClient.GetPluginInfo(ctx, req)
}
func (p *csiProxy) GetPluginCapabilities(ctx context.Context, req *csi.GetPluginCapabilitiesRequest) (*csi.GetPluginCapabilitiesResponse, error) {
	return p.idClient.GetPluginCapabilities(ctx, req)
}
func (p *csiProxy) Probe(ctx context.Context, req *csi.ProbeRequest) (*csi.ProbeResponse, error) {
	return p.idClient.Probe(ctx, req)
}

func (p *csiProxy) CreateVolume(ctx context.Context, req *csi.CreateVolumeRequest) (*csi.CreateVolumeResponse, error) {
	return p.ctrlClient.CreateVolume(ctx, req)
}
func (p *csiProxy) DeleteVolume(ctx context.Context, req *csi.DeleteVolumeRequest) (*csi.DeleteVolumeResponse, error) {
	return p.ctrlClient.DeleteVolume(ctx, req)
}
func (p *csiProxy) ControllerPublishVolume(ctx context.Context, req *csi.ControllerPublishVolumeRequest) (*csi.ControllerPublishVolumeResponse, error) {
	return p.ctrlClient.ControllerPublishVolume(ctx, req)
}
func (p *csiProxy) ControllerUnpublishVolume(ctx context.Context, req *csi.ControllerUnpublishVolumeRequest) (*csi.ControllerUnpublishVolumeResponse, error) {
	return p.ctrlClient.ControllerUnpublishVolume(ctx, req)
}
func (p *csiProxy) ValidateVolumeCapabilities(ctx context.Context, req *csi.ValidateVolumeCapabilitiesRequest) (*csi.ValidateVolumeCapabilitiesResponse, error) {
	return p.ctrlClient.ValidateVolumeCapabilities(ctx, req)
}
func (p *csiProxy) ListVolumes(ctx context.Context, req *csi.ListVolumesRequest) (*csi.ListVolumesResponse, error) {
	return p.ctrlClient.ListVolumes(ctx, req)
}
func (p *csiProxy) GetCapacity(ctx context.Context, req *csi.GetCapacityRequest) (*csi.GetCapacityResponse, error) {
	return p.ctrlClient.GetCapacity(ctx, req)
}
func (p *csiProxy) ControllerGetCapabilities(ctx context.Context, req *csi.ControllerGetCapabilitiesRequest) (*csi.ControllerGetCapabilitiesResponse, error) {
	return p.ctrlClient.ControllerGetCapabilities(ctx, req)
}
func (p *csiProxy) CreateSnapshot(ctx context.Context, req *csi.CreateSnapshotRequest) (*csi.CreateSnapshotResponse, error) {
	return p.ctrlClient.CreateSnapshot(ctx, req)
}
func (p *csiProxy) DeleteSnapshot(ctx context.Context, req *csi.DeleteSnapshotRequest) (*csi.DeleteSnapshotResponse, error) {
	return p.ctrlClient.DeleteSnapshot(ctx, req)
}
func (p *csiProxy) ListSnapshots(ctx context.Context, req *csi.ListSnapshotsRequest) (*csi.ListSnapshotsResponse, error) {
	return p.ctrlClient.ListSnapshots(ctx, req)
}
func (p *csiProxy) ControllerGetVolume(ctx context.Context, req *csi.ControllerGetVolumeRequest) (*csi.ControllerGetVolumeResponse, error) {
	return p.ctrlClient.ControllerGetVolume(ctx, req)
}

func (p *csiProxy) ControllerExpandVolume(ctx context.Context, req *csi.ControllerExpandVolumeRequest) (*csi.ControllerExpandVolumeResponse, error) {
	origBytes := req.GetCapacityRange().GetRequiredBytes()
	roundUpAdd := envInt64("ROUNDUP_ADD_BYTES", 0)
	if roundUpAdd > 0 && req.CapacityRange != nil {
		// Round up the actual backend resize request (just like cloud block storage
		// rounding 10.1Gi -> 11Gi) so upstream hostpathplugin allocates the rounded size.
		req.CapacityRange.RequiredBytes = origBytes + roundUpAdd
		log.Printf("[proxy] ControllerExpandVolume vol=%s req=%d -> rounded=%d",
			req.GetVolumeId(), origBytes, req.CapacityRange.RequiredBytes)
	}
	resp, err := p.ctrlClient.ControllerExpandVolume(ctx, req)
	if err != nil {
		log.Printf("[proxy] ControllerExpandVolume vol=%s err=%v", req.GetVolumeId(), err)
		return nil, err
	}
	if override := envBoolPtr("OVERRIDE_NODE_EXPANSION_REQUIRED"); override != nil {
		resp.NodeExpansionRequired = *override
	}
	log.Printf("[proxy] ControllerExpandVolume vol=%s resp.CapacityBytes=%d resp.NodeExpansionRequired=%v",
		req.GetVolumeId(), resp.GetCapacityBytes(), resp.GetNodeExpansionRequired())
	return resp, nil
}

func (p *csiProxy) NodeStageVolume(ctx context.Context, req *csi.NodeStageVolumeRequest) (*csi.NodeStageVolumeResponse, error) {
	return p.nodeClient.NodeStageVolume(ctx, req)
}
func (p *csiProxy) NodeUnstageVolume(ctx context.Context, req *csi.NodeUnstageVolumeRequest) (*csi.NodeUnstageVolumeResponse, error) {
	return p.nodeClient.NodeUnstageVolume(ctx, req)
}
func (p *csiProxy) NodePublishVolume(ctx context.Context, req *csi.NodePublishVolumeRequest) (*csi.NodePublishVolumeResponse, error) {
	return p.nodeClient.NodePublishVolume(ctx, req)
}
func (p *csiProxy) NodeUnpublishVolume(ctx context.Context, req *csi.NodeUnpublishVolumeRequest) (*csi.NodeUnpublishVolumeResponse, error) {
	return p.nodeClient.NodeUnpublishVolume(ctx, req)
}
func (p *csiProxy) NodeGetVolumeStats(ctx context.Context, req *csi.NodeGetVolumeStatsRequest) (*csi.NodeGetVolumeStatsResponse, error) {
	return p.nodeClient.NodeGetVolumeStats(ctx, req)
}
func (p *csiProxy) NodeExpandVolume(ctx context.Context, req *csi.NodeExpandVolumeRequest) (*csi.NodeExpandVolumeResponse, error) {
	log.Printf("[proxy] NodeExpandVolume vol=%s reqBytes=%d path=%s",
		req.GetVolumeId(), req.GetCapacityRange().GetRequiredBytes(), req.GetVolumePath())
	resp, err := p.nodeClient.NodeExpandVolume(ctx, req)
	log.Printf("[proxy] NodeExpandVolume vol=%s respBytes=%d err=%v",
		req.GetVolumeId(), resp.GetCapacityBytes(), err)
	return resp, err
}
func (p *csiProxy) NodeGetCapabilities(ctx context.Context, req *csi.NodeGetCapabilitiesRequest) (*csi.NodeGetCapabilitiesResponse, error) {
	return p.nodeClient.NodeGetCapabilities(ctx, req)
}
func (p *csiProxy) NodeGetInfo(ctx context.Context, req *csi.NodeGetInfoRequest) (*csi.NodeGetInfoResponse, error) {
	return p.nodeClient.NodeGetInfo(ctx, req)
}

// ============================================================================
// Mode 2: Minimal multi-node RWX CSI driver for Finding #1 reproduction
// (Paired with 100% unmodified upstream csi-provisioner, csi-resizer, kubelet)
// ============================================================================

type rwxDriver struct {
	csi.UnimplementedIdentityServer
	csi.UnimplementedControllerServer
	csi.UnimplementedNodeServer

	driverName string
	nodeID     string

	mu   sync.Mutex
	vols map[string]int64
}

func (d *rwxDriver) GetPluginInfo(ctx context.Context, req *csi.GetPluginInfoRequest) (*csi.GetPluginInfoResponse, error) {
	return &csi.GetPluginInfoResponse{Name: d.driverName, VendorVersion: "0.1.0"}, nil
}
func (d *rwxDriver) GetPluginCapabilities(ctx context.Context, req *csi.GetPluginCapabilitiesRequest) (*csi.GetPluginCapabilitiesResponse, error) {
	return &csi.GetPluginCapabilitiesResponse{
		Capabilities: []*csi.PluginCapability{
			{Type: &csi.PluginCapability_Service_{
				Service: &csi.PluginCapability_Service{Type: csi.PluginCapability_Service_CONTROLLER_SERVICE},
			}},
			{Type: &csi.PluginCapability_VolumeExpansion_{
				VolumeExpansion: &csi.PluginCapability_VolumeExpansion{Type: csi.PluginCapability_VolumeExpansion_ONLINE},
			}},
		},
	}, nil
}
func (d *rwxDriver) Probe(ctx context.Context, req *csi.ProbeRequest) (*csi.ProbeResponse, error) {
	return &csi.ProbeResponse{}, nil
}

func (d *rwxDriver) ControllerGetCapabilities(ctx context.Context, req *csi.ControllerGetCapabilitiesRequest) (*csi.ControllerGetCapabilitiesResponse, error) {
	caps := []csi.ControllerServiceCapability_RPC_Type{
		csi.ControllerServiceCapability_RPC_CREATE_DELETE_VOLUME,
		csi.ControllerServiceCapability_RPC_EXPAND_VOLUME,
	}
	out := make([]*csi.ControllerServiceCapability, 0, len(caps))
	for _, c := range caps {
		out = append(out, &csi.ControllerServiceCapability{
			Type: &csi.ControllerServiceCapability_Rpc{Rpc: &csi.ControllerServiceCapability_RPC{Type: c}},
		})
	}
	return &csi.ControllerGetCapabilitiesResponse{Capabilities: out}, nil
}

func (d *rwxDriver) CreateVolume(ctx context.Context, req *csi.CreateVolumeRequest) (*csi.CreateVolumeResponse, error) {
	sz := req.GetCapacityRange().GetRequiredBytes()
	if sz <= 0 {
		sz = 100 * 1024 * 1024
	}
	volID := "rwx-" + req.GetName()
	d.mu.Lock()
	d.vols[volID] = sz
	d.mu.Unlock()
	log.Printf("[rwx-ctrl] CreateVolume id=%s bytes=%d", volID, sz)
	return &csi.CreateVolumeResponse{
		Volume: &csi.Volume{VolumeId: volID, CapacityBytes: sz},
	}, nil
}

func (d *rwxDriver) DeleteVolume(ctx context.Context, req *csi.DeleteVolumeRequest) (*csi.DeleteVolumeResponse, error) {
	d.mu.Lock()
	delete(d.vols, req.GetVolumeId())
	d.mu.Unlock()
	return &csi.DeleteVolumeResponse{}, nil
}

func (d *rwxDriver) ControllerExpandVolume(ctx context.Context, req *csi.ControllerExpandVolumeRequest) (*csi.ControllerExpandVolumeResponse, error) {
	reqBytes := req.GetCapacityRange().GetRequiredBytes()
	d.mu.Lock()
	if cur := d.vols[req.GetVolumeId()]; reqBytes > cur {
		d.vols[req.GetVolumeId()] = reqBytes
	}
	d.mu.Unlock()
	log.Printf("[rwx-ctrl] ControllerExpandVolume id=%s bytes=%d nodeExpansionRequired=true", req.GetVolumeId(), reqBytes)
	return &csi.ControllerExpandVolumeResponse{
		CapacityBytes:         reqBytes,
		NodeExpansionRequired: true,
	}, nil
}

func (d *rwxDriver) NodeGetInfo(ctx context.Context, req *csi.NodeGetInfoRequest) (*csi.NodeGetInfoResponse, error) {
	return &csi.NodeGetInfoResponse{NodeId: d.nodeID}, nil
}

func (d *rwxDriver) NodeGetCapabilities(ctx context.Context, req *csi.NodeGetCapabilitiesRequest) (*csi.NodeGetCapabilitiesResponse, error) {
	return &csi.NodeGetCapabilitiesResponse{
		Capabilities: []*csi.NodeServiceCapability{
			{Type: &csi.NodeServiceCapability_Rpc{
				Rpc: &csi.NodeServiceCapability_RPC{Type: csi.NodeServiceCapability_RPC_EXPAND_VOLUME},
			}},
		},
	}, nil
}

func (d *rwxDriver) NodePublishVolume(ctx context.Context, req *csi.NodePublishVolumeRequest) (*csi.NodePublishVolumeResponse, error) {
	target := req.GetTargetPath()
	if err := os.MkdirAll(target, 0755); err != nil {
		return nil, status.Errorf(codes.Internal, "mkdir %s: %v", target, err)
	}
	if err := syscall.Mount("tmpfs", target, "tmpfs", 0, "size=16m"); err != nil && err != syscall.EBUSY {
		return nil, status.Errorf(codes.Internal, "mount tmpfs %s: %v", target, err)
	}
	log.Printf("[rwx-node %s] NodePublishVolume id=%s target=%s", d.nodeID, req.GetVolumeId(), target)
	return &csi.NodePublishVolumeResponse{}, nil
}

func (d *rwxDriver) NodeUnpublishVolume(ctx context.Context, req *csi.NodeUnpublishVolumeRequest) (*csi.NodeUnpublishVolumeResponse, error) {
	_ = syscall.Unmount(req.GetTargetPath(), 0)
	_ = os.RemoveAll(req.GetTargetPath())
	log.Printf("[rwx-node %s] NodeUnpublishVolume id=%s target=%s", d.nodeID, req.GetVolumeId(), req.GetTargetPath())
	return &csi.NodeUnpublishVolumeResponse{}, nil
}

func (d *rwxDriver) NodeExpandVolume(ctx context.Context, req *csi.NodeExpandVolumeRequest) (*csi.NodeExpandVolumeResponse, error) {
	failNode := strings.TrimSpace(os.Getenv("FAIL_NODE_EXPAND_ON_NODE"))
	delayMs := envInt64("NODE_EXPAND_DELAY_MS", 0)
	if failNode != "" && failNode == d.nodeID {
		if delayMs > 0 {
			log.Printf("[rwx-node %s] NodeExpandVolume delaying %dms before returning InvalidArgument", d.nodeID, delayMs)
			time.Sleep(time.Duration(delayMs) * time.Millisecond)
		}
		log.Printf("[rwx-node %s] NodeExpandVolume INJECTED codes.InvalidArgument for vol=%s bytes=%d",
			d.nodeID, req.GetVolumeId(), req.GetCapacityRange().GetRequiredBytes())
		return nil, status.Errorf(codes.InvalidArgument, "injected node-local infeasible error on %s", d.nodeID)
	}
	log.Printf("[rwx-node %s] NodeExpandVolume SUCCEEDED vol=%s bytes=%d",
		d.nodeID, req.GetVolumeId(), req.GetCapacityRange().GetRequiredBytes())
	return &csi.NodeExpandVolumeResponse{CapacityBytes: req.GetCapacityRange().GetRequiredBytes()}, nil
}

func listenUnix(endpoint string) (net.Listener, error) {
	addr := strings.TrimPrefix(endpoint, "unix://")
	if err := os.MkdirAll(filepath.Dir(addr), 0755); err != nil {
		return nil, err
	}
	_ = os.Remove(addr)
	return net.Listen("unix", addr)
}

func main() {
	mode := flag.String("mode", "proxy", "proxy | rwx-driver")
	endpoint := flag.String("endpoint", "unix:///csi/proxy.sock", "listen unix socket")
	upstream := flag.String("upstream", "unix:///csi/csi.sock", "upstream unix socket (proxy mode)")
	driverName := flag.String("drivername", "rwx-repro.csi.k8s.io", "CSI driver name (rwx-driver mode)")
	nodeID := flag.String("nodeid", "", "node name (rwx-driver mode)")
	flag.Parse()

	lis, err := listenUnix(*endpoint)
	if err != nil {
		log.Fatalf("listen %s: %v", *endpoint, err)
	}
	srv := grpc.NewServer()

	switch *mode {
	case "proxy":
		upAddr := strings.TrimPrefix(*upstream, "unix://")
		for i := 0; i < 60; i++ {
			if _, err := os.Stat(upAddr); err == nil {
				break
			}
			time.Sleep(500 * time.Millisecond)
		}
		conn, err := grpc.NewClient(
			"unix://"+upAddr,
			grpc.WithTransportCredentials(insecure.NewCredentials()),
		)
		if err != nil {
			log.Fatalf("dial %s: %v", *upstream, err)
		}
		p := &csiProxy{
			idClient:   csi.NewIdentityClient(conn),
			ctrlClient: csi.NewControllerClient(conn),
			nodeClient: csi.NewNodeClient(conn),
		}
		csi.RegisterIdentityServer(srv, p)
		csi.RegisterControllerServer(srv, p)
		csi.RegisterNodeServer(srv, p)
		log.Printf("csi-proxy listening on %s -> forwarding to %s", *endpoint, *upstream)
	case "rwx-driver":
		nid := *nodeID
		if nid == "" {
			nid = os.Getenv("NODE_NAME")
		}
		d := &rwxDriver{
			driverName: *driverName,
			nodeID:     nid,
			vols:       make(map[string]int64),
		}
		csi.RegisterIdentityServer(srv, d)
		csi.RegisterControllerServer(srv, d)
		csi.RegisterNodeServer(srv, d)
		log.Printf("rwx-driver (%s) node=%s listening on %s", *driverName, nid, *endpoint)
	default:
		log.Fatalf("unknown mode %q", *mode)
	}

	if err := srv.Serve(lis); err != nil {
		log.Fatalf("serve: %v", err)
	}
}

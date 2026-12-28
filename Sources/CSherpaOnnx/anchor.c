// Declarations only: c-api.h is the unmodified sherpa-onnx header matching the
// version pinned in scripts/fetch-sherpa-onnx.sh. The library is not linked;
// SherpaOnnxLibrary.swift opens it with dlopen, so calling these functions
// directly from Swift fails at link time.

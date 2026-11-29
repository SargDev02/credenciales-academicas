import { securityHeaders } from "@raes/web-core/security";
import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  poweredByHeader: false,
  // Share tokens / Auth callback codes can be present in URLs. Keep incoming
  // paths and Server Action invocations out of Next's development console.
  logging: { incomingRequests: false, serverFunctions: false, browserToTerminal: false },
  transpilePackages: ["@raes/web-core"],
  async headers() {
    return [{ source: "/api/:path*", headers: [
      ...securityHeaders(process.env.NODE_ENV === "production"),
      { key: "Cache-Control", value: "private, no-store" },
      { key: "Content-Security-Policy", value: "default-src 'none'; frame-ancestors 'none'; base-uri 'none'" },
    ] }];
  },
  serverExternalPackages: ["tesseract.js"],
  // tesseract.js starts its Node worker from a file path at runtime, so file
  // tracing cannot see it. Ship the package, its WASM core and dependencies
  // with the OCR route; otherwise serverless hosts fail with MODULE_NOT_FOUND.
  outputFileTracingIncludes: {
    "/api/v1/identity-verifications": [
      "../../node_modules/.pnpm/{tesseract.js,tesseract.js-core,regenerator-runtime,node-fetch,whatwg-url,tr46,webidl-conversions,bmp-js,is-url,zlibjs,wasm-feature-detect,idb-keyval}@*/node_modules/**/*",
    ],
  },
};

export default nextConfig;

import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  cacheComponents: true,
  partialPrefetching: true,
  experimental: {
    serverActions: {
      // Playground uploads. Vercel caps a function's request body at 4.5 MB.
      bodySizeLimit: "4.4mb",
    },
  },
};

export default nextConfig;

import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  reactStrictMode: true,
  // Transpile the shared workspace package so its .ts source is bundled.
  transpilePackages: ["@netlodge/shared"],
};

export default nextConfig;

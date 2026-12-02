import react from "@vitejs/plugin-react"
import { defineConfig } from "vite"

// Relative base so the build works under https://<user>.github.io/pylon/ without hard-coding the repo name.
export default defineConfig({
  base: "./",
  plugins: [react()],
})

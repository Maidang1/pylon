export type Field = {
  name: string
  value: string
  description: string
}

export type ConfigurationGroup = {
  id: string
  title: string
  purpose: string
  location: string
  activation: string
  fields: Field[]
  example: string
  format: "json" | "shell" | "toml"
  implementation: string
  sources: string[]
  guide: "models" | "workspace" | "factory" | "goals" | "sessions" | "clients"
}

export const sourceUrl = (file: string) =>
  `https://github.com/Maidang1/pylon/blob/main/${file}`

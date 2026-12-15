// Public (browser-safe) Supabase config. The anon/publishable key is designed to be public;
// security comes from RLS. Fallbacks keep the app working when the host did not inject
// VITE_* variables at build time. NEVER put the service-role key here.
const FALLBACK_URL = "https://jhhvvivlpwqjbbsfqfor.supabase.co";
const FALLBACK_PUBLISHABLE_KEY = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImpoaHZ2aXZscHdxamJic2ZxZm9yIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODA0MDkzOTYsImV4cCI6MjA5NTk4NTM5Nn0.WPFByKE4Rbnva2wvuIaoouUiFgonWeaB8DpAEPwRNWo";

const proc: Record<string, string | undefined> =
  typeof process !== "undefined" && process.env ? process.env : {};

export function getSupabaseUrl(): string {
  return import.meta.env.VITE_SUPABASE_URL || proc.SUPABASE_URL || FALLBACK_URL;
}

export function getSupabasePublishableKey(): string {
  return (
    import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY ||
    proc.SUPABASE_PUBLISHABLE_KEY ||
    FALLBACK_PUBLISHABLE_KEY
  );
}

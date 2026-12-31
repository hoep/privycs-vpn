// Whether a profile asks for a user name and password (with or without saved
// ones). The backend decides for real; this only shows or hides the button.
export function wantsLogin(cfg: any): boolean {
  return cfg?.protocol === 'openvpn' && /^\s*<?auth-user-pass\b/m.test(cfg.config_content ?? '')
}

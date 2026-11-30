import { observeAuthHeaders } from './auth-header-observer.mjs';

observeAuthHeaders(['/.well-known/oauth-authorization-server', '/register', '/authorize', '/token']);

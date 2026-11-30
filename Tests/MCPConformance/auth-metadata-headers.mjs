import { observeAuthHeaders } from './auth-header-observer.mjs';

observeAuthHeaders(['/authorize', '/token', '/tenant1/authorize', '/tenant1/token']);

# BTCYield Domain Configuration

## Primary Domain
- **Production**: https://ybtc.app
- **Staging**: https://staging.ybtc.app
- **API**: https://api.ybtc.app

## Secondary Domain
- **Marketing Site**: https://yieldbtc.app
- **Documentation**: https://docs.yieldbtc.app

## Subdomains Structure
- `app.ybtc.app` - Main application
- `api.ybtc.app` - Backend API
- `ws.ybtc.app` - WebSocket server
- `ipfs.ybtc.app` - IPFS gateway
- `monitoring.ybtc.app` - Grafana dashboards

## DNS Configuration Required
1. Point both domains to your hosting provider
2. Configure SSL certificates
3. Set up CDN (CloudFlare recommended)
4. Configure email records (SPF, DKIM, DMARC)

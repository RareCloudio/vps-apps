// PM2's description of the app: `pm2 start ecosystem.config.cjs` starts it, `pm2 reload
// ecosystem.config.cjs` reloads it after a deploy, and `pm2 save` keeps the list for the next boot.
// Your own app can keep this file: change script (or use script: 'npm' with args: 'start'), and
// keep PORT at 3000, the port the HTTPS proxy sends your domain's visitors to.
module.exports = {
  apps: [
    {
      name: 'app',
      cwd: '/home/node/app',
      script: 'server.js',
      env: {
        NODE_ENV: 'production',
        PORT: '3000',
      },
    },
  ],
};

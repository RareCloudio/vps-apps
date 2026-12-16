// PM2's settings for your app, in your home folder so any repository you clone into ~/app runs with
// them: PM2 runs `npm start` there, so your package.json needs a start script.
//   First deploy: pm2 startOrReload ~/ecosystem.config.cjs --update-env && pm2 save
//   After an update: pm2 reload ~/ecosystem.config.cjs --update-env && pm2 save
// Your app must listen on PORT (3000): the HTTPS proxy sends your domain's visitors there. This file
// is yours: add your own environment variables under env, then reload with --update-env.
module.exports = {
  apps: [
    {
      name: 'app',
      cwd: '/home/node/app',
      script: 'npm',
      args: 'start',
      env: {
        NODE_ENV: 'production',
        PORT: '3000',
      },
    },
  ],
};

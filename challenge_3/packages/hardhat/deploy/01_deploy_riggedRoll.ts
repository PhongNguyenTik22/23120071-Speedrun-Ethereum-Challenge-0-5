import { artifacts, deployScript } from "../rocketh/deploy.js";

export default deployScript(
  async env => {
    const diceGame = env.get("DiceGame");
    const diceGameAddress = diceGame.address;

    const riggedRoll = await env.deploy("RiggedRoll", {
      account: env.namedAccounts.deployer,
      artifact: artifacts.RiggedRoll,
      args: [diceGameAddress],
    });

    // Optional: replace FRONTEND_ADDRESS with your UI wallet address if different from deployer.
    const FRONTEND_ADDRESS = "0x98f7D72F183F0daFf89a0B161E21ab4D9A1C24D3";
    if (FRONTEND_ADDRESS && FRONTEND_ADDRESS.trim().length > 0) {
      try {
        await env.execute(riggedRoll, {
          functionName: "transferOwnership",
          args: [FRONTEND_ADDRESS as `0x${string}`],
          account: env.namedAccounts.deployer,
        });
      } catch (err) {
        console.log(err);
      }
    }
  },
  { tags: ["RiggedRoll"] },
);

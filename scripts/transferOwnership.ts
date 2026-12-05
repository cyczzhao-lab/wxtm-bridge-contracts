import hre from 'hardhat'
import { HardhatRuntimeEnvironment } from 'hardhat/types'

export interface TransferOwnershipOptions {
    contractAddress?: string
    newOwner?: string
    syncDelegate?: boolean
}

export async function transferOwnership(
    env: Pick<HardhatRuntimeEnvironment, 'deployments' | 'ethers' | 'network'> = hre,
    options: TransferOwnershipOptions = {}
): Promise<{ skipped: boolean; delegateTxHash?: string; ownershipTxHash?: string }> {
    const { ethers, deployments } = env
    const contractAddress =
        options.contractAddress?.trim() ||
        process.env.CONTRACT_ADDRESS?.trim() ||
        (await deployments.getOrNull('wXTM'))?.address

    if (
        !contractAddress ||
        !ethers.utils.isAddress(contractAddress) ||
        contractAddress === ethers.constants.AddressZero
    ) {
        throw new Error(
            `Missing or invalid contract address on "${env.network.name}": set CONTRACT_ADDRESS or record deployments/${env.network.name}/wXTM.json`
        )
    }

    const newOwner = options.newOwner?.trim() || process.env.NEW_OWNER?.trim()
    if (!newOwner || !ethers.utils.isAddress(newOwner) || newOwner === ethers.constants.AddressZero) {
        throw new Error('Missing or invalid NEW_OWNER: provide a non-zero checksummed or hex address')
    }

    if ((await ethers.provider.getCode(contractAddress)) === '0x') {
        throw new Error(`Target contract ${contractAddress} on "${env.network.name}" has no contract code`)
    }

    const [signer] = await ethers.getSigners()
    if (!signer) {
        throw new Error(`No signer configured for network "${env.network.name}"`)
    }
    const signerAddress = await signer.getAddress()

    const contract = await ethers.getContractAt('wXTM', contractAddress, signer)
    const currentOwner: string = await contract.owner()
    if (currentOwner.toLowerCase() !== signerAddress.toLowerCase()) {
        throw new Error(`Signer ${signerAddress} is not the current owner (${currentOwner}) of ${contractAddress}`)
    }

    const syncDelegate = options.syncDelegate ?? process.env.SYNC_LZ_DELEGATE !== 'false'
    let delegateTxHash: string | undefined
    if (syncDelegate) {
        // OAppCore.setDelegate is onlyOwner: update the LayerZero EndpointV2 delegate BEFORE transferring ownership
        const delegateTx = await contract.setDelegate(newOwner)
        delegateTxHash = delegateTx.hash
        await delegateTx.wait()
    }

    if (currentOwner.toLowerCase() === newOwner.toLowerCase()) {
        console.log(`Contract ${contractAddress} is already owned by ${newOwner}; skipping ownership transfer`)
        return { skipped: true, delegateTxHash }
    }

    const tx = await contract.transferOwnership(newOwner)
    console.log('Transaction hash: ', tx.hash)

    await tx.wait()
    const updatedOwner: string = await contract.owner()
    if (updatedOwner.toLowerCase() !== newOwner.toLowerCase()) {
        throw new Error(`Ownership of ${contractAddress} remained ${updatedOwner}; expected ${newOwner}`)
    }
    console.log('Transaction processed successfully!')
    return { skipped: false, delegateTxHash, ownershipTxHash: tx.hash }
}

if (require.main === module) {
    transferOwnership().catch((error) => {
        console.error(error)
        process.exitCode = 1
    })
}

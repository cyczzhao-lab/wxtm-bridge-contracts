import hre from 'hardhat'
import { HardhatRuntimeEnvironment } from 'hardhat/types'

export interface GrantRoleOptions {
    contractAddress?: string
    grantee?: string
    role?: string
}

export async function grantRole(
    env: Pick<HardhatRuntimeEnvironment, 'deployments' | 'ethers' | 'network'> = hre,
    options: GrantRoleOptions = {}
): Promise<{ skipped: boolean; txHash?: string }> {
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
            `Missing or invalid target contract address on "${env.network.name}": set CONTRACT_ADDRESS or record deployments/${env.network.name}/wXTM.json`
        )
    }

    const grantee =
        options.grantee?.trim() ||
        process.env.GRANTEE_ADDRESS?.trim() ||
        (await deployments.getOrNull('wXTMController'))?.address

    if (!grantee || !ethers.utils.isAddress(grantee) || grantee === ethers.constants.AddressZero) {
        throw new Error(
            `Missing or invalid grantee address on "${env.network.name}": set GRANTEE_ADDRESS or record deployments/${env.network.name}/wXTMController.json`
        )
    }

    if ((await ethers.provider.getCode(contractAddress)) === '0x') {
        throw new Error(`Target contract ${contractAddress} on "${env.network.name}" has no contract code`)
    }
    if ((await ethers.provider.getCode(grantee)) === '0x') {
        throw new Error(`Role grantee ${grantee} on "${env.network.name}" has no contract code`)
    }

    const rawRole = options.role?.trim() || process.env.ROLE_NAME?.trim() || 'MINTER_ROLE'
    const roleHash = ethers.utils.isHexString(rawRole, 32) ? rawRole : ethers.utils.id(rawRole)

    const [signer] = await ethers.getSigners()
    if (!signer) {
        throw new Error(`No signer configured for network "${env.network.name}"`)
    }

    const contract = await ethers.getContractAt('wXTM', contractAddress, signer)
    if (await contract.hasRole(roleHash, grantee)) {
        console.log(`Role ${roleHash} already granted to ${grantee} on ${contractAddress}; skipping`)
        return { skipped: true }
    }

    const adminRole: string = await contract.getRoleAdmin(roleHash)
    const signerAddress = await signer.getAddress()
    if (!(await contract.hasRole(adminRole, signerAddress))) {
        throw new Error(`Signer ${signerAddress} lacks admin role ${adminRole} on ${contractAddress}`)
    }

    const tx = await contract.grantRole(roleHash, grantee)
    console.log('Transaction hash: ', tx.hash)

    await tx.wait()
    if (!(await contract.hasRole(roleHash, grantee))) {
        throw new Error(`Role ${roleHash} was not recorded for ${grantee} on ${contractAddress} after grantRole`)
    }
    console.log('Transaction processed successfully!')
    return { skipped: false, txHash: tx.hash }
}

if (require.main === module) {
    grantRole().catch((error) => {
        console.error(error)
        process.exitCode = 1
    })
}

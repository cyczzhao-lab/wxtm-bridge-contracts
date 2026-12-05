import hre from 'hardhat'
import { HardhatRuntimeEnvironment } from 'hardhat/types'

export interface TransferEthOptions {
    recipient?: string
    amountETH?: string
    sender?: string
}

function validateRecipient(ethers: HardhatRuntimeEnvironment['ethers'], recipient?: string): string {
    const trimmed = recipient?.trim()
    if (!trimmed || !ethers.utils.isAddress(trimmed) || trimmed === ethers.constants.AddressZero) {
        throw new Error('Missing or invalid RECIPIENT_ADDRESS: provide a non-zero Ethereum address')
    }
    return ethers.utils.getAddress(trimmed)
}

export async function transferETH(
    env: Pick<HardhatRuntimeEnvironment, 'ethers'> = hre,
    options: TransferEthOptions = {}
): Promise<{ txHash: string; amountSent: string }> {
    const { ethers } = env
    const recipient = validateRecipient(
        ethers,
        options.recipient ?? process.env.RECIPIENT_ADDRESS ?? '0xe178b64Acf345A48a5a9FD34CA4F8d9cbA864fCB'
    )
    const amountETH = (options.amountETH ?? process.env.AMOUNT_ETH ?? '0.03').trim()
    const value = ethers.utils.parseEther(amountETH)
    if (value.lte(0)) {
        throw new Error(`Invalid transfer amount "${amountETH}": must be strictly positive`)
    }

    const deployer = options.sender ? await ethers.getSigner(options.sender) : (await ethers.getSigners())[0]
    if (!deployer) {
        throw new Error('No signer available to send ETH')
    }
    const senderAddress = await deployer.getAddress()
    const balance = await ethers.provider.getBalance(senderAddress)
    if (balance.lte(value)) {
        throw new Error(`Insufficient ETH balance (${balance.toString()}) to send ${value.toString()} wei plus gas`)
    }

    const network = await ethers.provider.getNetwork()
    console.log(`Network Name: ${network.name}`)
    console.log(`Sending ${amountETH} ETH from ${senderAddress} to ${recipient}`)

    const gasLimit = await ethers.provider.estimateGas({
        from: senderAddress,
        to: recipient,
        value,
    })

    const tx = await deployer.sendTransaction({
        to: recipient,
        value,
        gasLimit,
    })

    console.log('Transaction hash: ', tx.hash)

    await tx.wait()
    console.log('Transaction processed successfully!')
    return { txHash: tx.hash, amountSent: value.toString() }
}

export async function transferFullEthBalance(
    env: Pick<HardhatRuntimeEnvironment, 'ethers'> = hre,
    options: Omit<TransferEthOptions, 'amountETH'> = {}
): Promise<{ txHash: string; amountSent: string }> {
    const { ethers } = env
    const recipient = validateRecipient(
        ethers,
        options.recipient ?? process.env.RECIPIENT_ADDRESS ?? '0xaBEc0A839deb18312D805Fd25dfA13aE7f1eEdA3'
    )

    const deployer = options.sender ? await ethers.getSigner(options.sender) : (await ethers.getSigners())[0]
    if (!deployer) {
        throw new Error('No signer available to sweep ETH')
    }
    const senderAddress = await deployer.getAddress()

    const network = await ethers.provider.getNetwork()
    console.log(`Network Name: ${network.name}`)

    const balance = await ethers.provider.getBalance(senderAddress)
    if (balance.isZero()) {
        throw new Error(`Insufficient ETH balance (0) on ${senderAddress} to cover gas cost`)
    }
    const estimatedGas = await ethers.provider.estimateGas({
        from: senderAddress,
        to: recipient,
        value: ethers.constants.One,
    })
    const minGas = ethers.BigNumber.from(21000)
    // Add 10% gas headroom for contract recipients (e.g., Safe fallback receive)
    const gasLimit = estimatedGas.gt(minGas) ? estimatedGas.mul(110).div(100) : minGas

    const feeData = await ethers.provider.getFeeData()
    const maxFeePerGas = feeData.maxFeePerGas
    const maxPriorityFeePerGas = feeData.maxPriorityFeePerGas
    const useEip1559 = maxFeePerGas != null && maxPriorityFeePerGas != null
    const effectiveMaxGasPrice = maxFeePerGas != null ? maxFeePerGas : await ethers.provider.getGasPrice()

    const gasCost = effectiveMaxGasPrice.mul(gasLimit)
    const gasBuffer = gasCost.div(20) // 5% buffer
    const totalGasCost = gasCost.add(gasBuffer)

    if (balance.lte(totalGasCost)) {
        throw new Error(
            `Insufficient ETH balance (${balance.toString()}) on ${senderAddress} to cover estimated gas cost (${totalGasCost.toString()})`
        )
    }

    const amountToSend = balance.sub(totalGasCost)
    console.log(`Sending ${amountToSend.toString()} wei from ${senderAddress} to ${recipient}`)

    const tx = await deployer.sendTransaction(
        useEip1559 && maxFeePerGas != null && maxPriorityFeePerGas != null
            ? {
                  to: recipient,
                  value: amountToSend,
                  gasLimit,
                  maxFeePerGas,
                  maxPriorityFeePerGas,
              }
            : {
                  to: recipient,
                  value: amountToSend,
                  gasLimit,
                  gasPrice: effectiveMaxGasPrice,
              }
    )

    console.log('Transaction hash: ', tx.hash)

    await tx.wait()
    console.log('Transaction processed successfully!')
    return { txHash: tx.hash, amountSent: amountToSend.toString() }
}

if (require.main === module) {
    const action = process.env.SWEEP_FULL_BALANCE === 'true' ? transferFullEthBalance : transferETH
    action().catch((error) => {
        console.error(error)
        process.exitCode = 1
    })
}

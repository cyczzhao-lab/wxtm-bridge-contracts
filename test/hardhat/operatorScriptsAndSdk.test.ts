import { rejects } from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

import { expect } from 'chai'
import { Contract, ContractFactory } from 'ethers'
import hre, { deployments, ethers } from 'hardhat'
import Proxy from 'hardhat-deploy/extendedArtifacts/TransparentUpgradeableProxy.json'

const ROOT = path.join(__dirname, '../..')
const TYPECHAIN_PKG_DIR = path.join(ROOT, 'wxtm-bridge-contracts-typechain')

describe('operator scripts, hardhat network config, and TypeChain SDK', function () {
    describe('TypeChain SDK package exports, lookup validation, and build hygiene', function () {
        it('re-exports chain constants from the package root entry point', async function () {
            const rootEntry = fs.readFileSync(path.join(TYPECHAIN_PKG_DIR, 'index.ts'), 'utf8')
            expect(rootEntry).to.match(/export \* from '\.\/utils\/chain'/)
            const pkgTsconfig = JSON.parse(fs.readFileSync(path.join(TYPECHAIN_PKG_DIR, 'tsconfig.json'), 'utf8'))
            expect(pkgTsconfig.include).to.include('utils/**/*')
        })

        it('rejects prototype keys and non-positive or non-integer chainIds in getDeployments', async function () {
            const { getDeployments, getWtariChains } = await import('../../wxtm-bridge-contracts-typechain/deployments')
            for (const invalid of [
                0,
                -1,
                1.5,
                Number.NaN,
                Number.POSITIVE_INFINITY,
                'constructor' as unknown as number,
                '__proto__' as unknown as number,
                'toString' as unknown as number,
            ]) {
                const res = getDeployments(invalid)
                expect(res.wXTM).to.equal(undefined)
                expect(res.wTARI).to.equal(undefined)
                expect((res as Record<string, unknown>).name).to.equal(undefined)
            }
            // Verify prototype lookup is not performed by defining a temporary Object.prototype sentinel
            const proto = Object.prototype as Record<string, unknown>
            proto['999999999'] = { wXTM: '0x1111111111111111111111111111111111111111' }
            try {
                expect(getDeployments(999999999).wXTM).to.equal(undefined)
            } finally {
                delete proto['999999999']
            }
            for (const chainId of getWtariChains()) {
                expect(Number.isSafeInteger(chainId) && chainId > 0).to.equal(true)
            }
        })

        it('cleans stale typechain artifacts, strips hardhat.d.ts, and keeps eslint clean after package build', function () {
            this.timeout(60000)
            const staleDir = path.join(TYPECHAIN_PKG_DIR, 'typechain', 'stale')
            fs.mkdirSync(staleDir, { recursive: true })
            const staleFile = path.join(staleDir, 'GhostFactory.js')
            fs.writeFileSync(staleFile, "'use strict'\n")

            const build = spawnSync('npm', ['run', 'build'], {
                cwd: TYPECHAIN_PKG_DIR,
                encoding: 'utf8',
            })
            expect(build.status, build.stderr || build.stdout).to.equal(0)
            expect(fs.existsSync(staleFile)).to.equal(false)
            expect(fs.existsSync(path.join(TYPECHAIN_PKG_DIR, 'typechain', 'hardhat.d.ts'))).to.equal(false)

            const lint = spawnSync(
                path.join(ROOT, 'node_modules', '.bin', 'eslint'),
                ['wxtm-bridge-contracts-typechain/**/*.{js,ts,json}'],
                { cwd: ROOT, encoding: 'utf8' }
            )
            expect(lint.status, lint.stdout || lint.stderr).to.equal(0)
        })
    })

    describe('hardhat.config.ts network and KMS signer isolation', function () {
        it('omits local accounts on production wTARI networks, wires kmsKeyId on base-sepolia-testnet, and trims whitespace env vars', function () {
            const evalCode = `
                import hre from 'hardhat';
                const nets = hre.userConfig.networks ?? {};
                console.log(JSON.stringify({
                    mainnet: nets.mainnet,
                    baseMainnet: nets['base-mainnet'],
                    baseSepolia: nets['base-sepolia-testnet'],
                    sepolia: nets['sepolia-testnet'],
                }));
            `
            const withMnemonic = spawnSync(
                path.join(ROOT, 'node_modules', '.bin', 'ts-node'),
                ['--transpile-only', '-e', evalCode],
                {
                    cwd: ROOT,
                    encoding: 'utf8',
                    env: {
                        ...process.env,
                        MNEMONIC: 'test test test test test test test test test test test junk',
                        PRIVATE_KEY: '   ',
                        KMS_KEY_ID: '   ',
                    },
                }
            )
            expect(withMnemonic.status, withMnemonic.stderr).to.equal(0)
            const mnemonicLine = withMnemonic.stdout.trim().split('\n').pop() ?? '{}'
            const parsedMnemonic = JSON.parse(mnemonicLine)
            // Production base-mainnet must never attach plaintext accounts, matching mainnet
            expect(parsedMnemonic.mainnet.accounts).to.equal(undefined)
            expect(parsedMnemonic.baseMainnet.accounts).to.equal(undefined)
            // Whitespace KMS_KEY_ID must be trimmed to undefined
            expect(parsedMnemonic.sepolia.kmsKeyId).to.equal(undefined)
            expect(parsedMnemonic.baseMainnet.kmsKeyId).to.equal(undefined)

            const withKms = spawnSync(
                path.join(ROOT, 'node_modules', '.bin', 'ts-node'),
                ['--transpile-only', '-e', evalCode],
                {
                    cwd: ROOT,
                    encoding: 'utf8',
                    env: {
                        ...process.env,
                        MNEMONIC: 'test test test test test test test test test test test junk',
                        KMS_KEY_ID: 'alias/test-kms-deployer',
                    },
                }
            )
            expect(withKms.status, withKms.stderr).to.equal(0)
            expect(withKms.stderr).to.not.include('Could not find MNEMONIC or PRIVATE_KEY')
            const kmsLine = withKms.stdout.trim().split('\n').pop() ?? '{}'
            const parsedKms = JSON.parse(kmsLine)
            expect(parsedKms.baseSepolia.kmsKeyId).to.equal('alias/test-kms-deployer')
            expect(parsedKms.sepolia.kmsKeyId).to.equal('alias/test-kms-deployer')
            expect(parsedKms.baseSepolia.accounts).to.equal(undefined)
            expect(parsedKms.sepolia.accounts).to.equal(undefined)
        })
    })

    describe('Hardhat operator scripts (grantRole, transferOwnership, transferETH)', function () {
        let wxtm: Contract
        let endpointMock: Contract
        let controllerStubAddress: string

        beforeEach(async function () {
            const [deployer] = await ethers.getSigners()
            const EndpointV2Artifact = await deployments.getArtifact('EndpointV2')
            const EndpointV2Factory = new ContractFactory(EndpointV2Artifact.abi, EndpointV2Artifact.bytecode, deployer)
            endpointMock = await EndpointV2Factory.deploy(1, deployer.address)

            const wXTMFactory = await ethers.getContractFactory('wXTM', deployer)
            const impl = await wXTMFactory.deploy(endpointMock.address)

            const ProxyFactory = new ContractFactory(Proxy.abi, Proxy.bytecode, deployer)
            const [, proxyAdminOwner] = await ethers.getSigners()
            const proxy = await ProxyFactory.deploy(
                impl.address,
                proxyAdminOwner.address,
                wXTMFactory.interface.encodeFunctionData('initializeV1', ['WrappedXTM', 'wXTM', '1', deployer.address])
            )
            wxtm = wXTMFactory.attach(proxy.address)

            const controllerFactory = await ethers.getContractFactory('wXTMController', deployer)
            controllerStubAddress = (await controllerFactory.deploy()).address
        })

        it('grantRole rejects EOA/missing contracts instead of silent no-op txs and grants idempotently', async function () {
            const mod = (await import('../../scripts/grantRole')) as Record<string, unknown>
            expect(typeof mod.grantRole).to.equal('function')
            const runGrantRole = mod.grantRole as (
                env: typeof hre,
                opts?: { contractAddress?: string; grantee?: string; role?: string }
            ) => Promise<{ skipped: boolean; txHash?: string }>

            const [, , randomEoa] = await ethers.getSigners()
            await rejects(
                runGrantRole(hre, { contractAddress: randomEoa.address, grantee: controllerStubAddress }),
                /no contract code/i
            )
            await rejects(
                runGrantRole(hre, { contractAddress: wxtm.address, grantee: randomEoa.address }),
                /no contract code/i
            )

            const first = await runGrantRole(hre, {
                contractAddress: wxtm.address,
                grantee: controllerStubAddress,
            })
            expect(first.skipped).to.equal(false)
            expect(await wxtm.hasRole(ethers.utils.id('MINTER_ROLE'), controllerStubAddress)).to.equal(true)

            const second = await runGrantRole(hre, {
                contractAddress: wxtm.address,
                grantee: controllerStubAddress,
            })
            expect(second.skipped).to.equal(true)
        })

        it('transferOwnership validates addresses, rejects non-owners, and syncs LayerZero delegate before transferring owner', async function () {
            const mod = (await import('../../scripts/transferOwnership')) as Record<string, unknown>
            expect(typeof mod.transferOwnership).to.equal('function')
            const runTransferOwnership = mod.transferOwnership as (
                env: typeof hre,
                opts?: { contractAddress?: string; newOwner?: string; syncDelegate?: boolean }
            ) => Promise<{ skipped: boolean }>

            const [, , newOwner, outsider] = await ethers.getSigners()
            await rejects(
                runTransferOwnership(hre, {
                    contractAddress: wxtm.address,
                    newOwner: ethers.constants.AddressZero,
                }),
                /invalid|zero/i
            )
            await rejects(
                runTransferOwnership(hre, {
                    contractAddress: outsider.address,
                    newOwner: newOwner.address,
                }),
                /no contract code/i
            )

            const res = (await runTransferOwnership(hre, {
                contractAddress: wxtm.address,
                newOwner: newOwner.address,
            })) as { skipped: boolean; delegateTxHash?: string; ownershipTxHash?: string }
            expect(res.skipped).to.equal(false)
            expect(await wxtm.owner()).to.equal(newOwner.address)
            expect(await endpointMock.delegates(wxtm.address)).to.equal(newOwner.address)

            // Non-owner signer must be rejected before broadcasting
            await rejects(
                runTransferOwnership(hre, {
                    contractAddress: wxtm.address,
                    newOwner: outsider.address,
                }),
                /not the current owner/i
            )
        })

        it('transferFullEthBalance rejects dust balances cleanly and sweeps to contract recipients under EIP-1559', async function () {
            const mod = (await import('../../scripts/transferETH')) as Record<string, unknown>
            expect(typeof mod.transferFullEthBalance).to.equal('function')
            const runSweep = mod.transferFullEthBalance as (
                env: typeof hre,
                opts?: { recipient?: string; sender?: string }
            ) => Promise<{ amountSent: string }>

            // Create a fresh low-balance wallet that cannot afford gas
            const dustWallet = ethers.Wallet.createRandom().connect(ethers.provider)
            await ethers.provider.send('hardhat_setBalance', [dustWallet.address, '0x100'])
            const [, recipient] = await ethers.getSigners()
            await rejects(runSweep(hre, { sender: dustWallet.address, recipient: recipient.address }), /insufficient/i)

            // Payable contract recipient whose receive executes a cold SSTORE (> 43,000 gas; fails if gasLimit is hardcoded to 21,000)
            const contractRecipientAddress = ethers.Wallet.createRandom().address
            await ethers.provider.send('hardhat_setCode', [contractRecipientAddress, '0x600160005500'])

            // Non-payable contract recipient (CALLVALUE -> JUMPI revert): rejected during estimateGas(value=1) before broadcasting
            const nonPayableRecipient = ethers.Wallet.createRandom().address
            await ethers.provider.send('hardhat_setCode', [nonPayableRecipient, '0x34600657005b600080fd'])

            const fundedWallet = ethers.Wallet.createRandom().connect(ethers.provider)
            await ethers.provider.send('hardhat_setBalance', [
                fundedWallet.address,
                ethers.utils.parseEther('1').toHexString(),
            ])
            await ethers.provider.send('hardhat_impersonateAccount', [fundedWallet.address])
            try {
                await rejects(runSweep(hre, { sender: fundedWallet.address, recipient: nonPayableRecipient }))

                const beforeRecipient = await ethers.provider.getBalance(contractRecipientAddress)
                const swept = await runSweep(hre, {
                    sender: fundedWallet.address,
                    recipient: contractRecipientAddress,
                })
                expect(ethers.BigNumber.from(swept.amountSent).gt(0)).to.equal(true)
                const afterRecipient = await ethers.provider.getBalance(contractRecipientAddress)
                expect(afterRecipient.sub(beforeRecipient).toString()).to.equal(swept.amountSent)
            } finally {
                await ethers.provider.send('hardhat_stopImpersonatingAccount', [fundedWallet.address])
                await ethers.provider.send('hardhat_setCode', [contractRecipientAddress, '0x'])
                await ethers.provider.send('hardhat_setCode', [nonPayableRecipient, '0x'])
            }
        })
    })
})

/**********************************************************************************
 *                                                                                *
 * BthPS3 - Windows kernel-mode Bluetooth profile and bus driver                  *
 *                                                                                *
 * BSD 3-Clause License                                                           *
 *                                                                                *
 * Copyright (c) 2018-2026, Nefarius Software Solutions e.U.                      *
 * All rights reserved.                                                           *
 *                                                                                *
 * Redistribution and use in source and binary forms, with or without             *
 * modification, are permitted provided that the following conditions are met:    *
 *                                                                                *
 * 1. Redistributions of source code must retain the above copyright notice, this *
 *    list of conditions and the following disclaimer.                            *
 *                                                                                *
 * 2. Redistributions in binary form must reproduce the above copyright notice,   *
 *    this list of conditions and the following disclaimer in the documentation   *
 *    and/or other materials provided with the distribution.                      *
 *                                                                                *
 * 3. Neither the name of the copyright holder nor the names of its               *
 *    contributors may be used to endorse or promote products derived from        *
 *    this software without specific prior written permission.                    *
 *                                                                                *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"    *
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE      *
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE *
 * DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE   *
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL     *
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR     *
 * SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER     *
 * CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,  *
 * OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE  *
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.           *
 *                                                                                *
 **********************************************************************************/


#include "Driver.h"
#include "Bluetooth.Connection.tmh"
#include "BthPS3ETW.h"


_IRQL_requires_max_(DISPATCH_LEVEL)
NTSTATUS
BthPS3_QueueRemoteConnect(
	_In_ PBTHPS3_SERVER_CONTEXT Server,
	_In_ PINDICATION_PARAMETERS Parameters,
	_In_ ULONGLONG NameRetryDueTime
)
{
	BTHPS3_QWI_CONTEXT qwi = { 0 };
	qwi.IndicationCode = IndicationRemoteConnect;
	qwi.IndicationParameters = *Parameters;
	qwi.Server = Server;
	qwi.NameRetryDueTime = NameRetryDueTime;

	const DMFMODULE queue = NameRetryDueTime != 0
		? Server->NameRetryWorkItemModule
		: Server->Header.QueuedWorkItemModule;
	return DMF_QueuedWorkItem_Enqueue(queue, &qwi, sizeof(qwi));
}

 //
 // Gets invoked by parent bus if there's work for our driver
 // 
_IRQL_requires_max_(DISPATCH_LEVEL)
void
BthPS3_IndicationCallback(
	_In_ PVOID Context,
	_In_ INDICATION_CODE Indication,
	_In_ PINDICATION_PARAMETERS Parameters
)
{
	NTSTATUS status = STATUS_UNSUCCESSFUL;

	FuncEntry(TRACE_BTH);

	switch (Indication)
	{
	case IndicationAddReference:
		TraceVerbose(TRACE_BTH, "IndicationAddReference");
		break;
	case IndicationReleaseReference:
		TraceVerbose(TRACE_BTH, "IndicationReleaseReference");
		break;
	case IndicationRemoteConnect:
	{
		const PBTHPS3_SERVER_CONTEXT devCtx = (PBTHPS3_SERVER_CONTEXT)Context;

		TraceInformation(
			TRACE_BTH,
			"New connection for PSM 0x%04X from %012llX arrived",
			Parameters->Parameters.Connect.Request.PSM,
			Parameters->BtAddress
		);

		if (KeGetCurrentIrql() <= PASSIVE_LEVEL)
		{
			//
			// Main entry point for a new connection, decides if valid etc.
			// 
			L2CAP_PS3_HandleRemoteConnect(devCtx, Parameters, FALSE);

			break;
		}

		//
		// Can be DPC level, enqueue work item
		// 

		TraceVerbose(
			TRACE_BTH,
			"IRQL %!irql! too high, preparing async call",
			KeGetCurrentIrql()
		);

		if (!NT_SUCCESS(status = BthPS3_QueueRemoteConnect(devCtx, Parameters, 0)))
		{
			TraceError(
				TRACE_BTH,
				"DMF_QueuedWorkItem_Enqueue failed with status %!STATUS!",
				status
			);

			EventWriteRemoteConnectDispatchFailed(
				NULL,
				Parameters->BtAddress,
				Parameters->Parameters.Connect.Request.PSM,
				KeGetCurrentIrql(),
				status
			);

			(void)L2CAP_PS3_DenyRemoteConnect(devCtx, Parameters);
			break;
		}

		break;
	}
	case IndicationRemoteDisconnect:
	{
		//
		// We register L2CAP_PS3_ConnectionIndicationCallback for disconnect
		//
		NT_ASSERT(FALSE);
		break;
	}
	case IndicationRemoteConfigRequest:
	case IndicationRemoteConfigResponse:
	case IndicationFreeExtraOptions:
		break;
	}

	FuncExitNoReturn(TRACE_BTH);
}

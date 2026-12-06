/****** Object:  Table [dbo].[tblPickingItem]    Script Date: 2026. 11. 17. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[tblPickingItem](
	[id] [int] IDENTITY(1,1) NOT NULL,
	[StationID] [varchar](50) NOT NULL,
	[LocationGLABsID] [varchar](50) NOT NULL,
	[PickingItemGLABsID] [varchar](50) NOT NULL,
	[CargoOperationItemGLABsID] [varchar](50) NULL,
	[CargoItemID] [int] NULL,
	[TransportID] [varchar](100) NULL,
	[DeliveryNo] [varchar](100) NULL,
	[Qty] [numeric](12, 3) NOT NULL,
PRIMARY KEY CLUSTERED 
(
	[id] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY]
) ON [PRIMARY]
GO

CREATE NONCLUSTERED INDEX [IX_tblPickingItem_StationID] ON [dbo].[tblPickingItem]
(
	[StationID] ASC,
	[LocationGLABsID] ASC
)
INCLUDE([CargoItemID], [TransportID], [DeliveryNo], [Qty]) ON [PRIMARY]
GO

CREATE NONCLUSTERED INDEX [IX_tblPickingItem_Delivery] ON [dbo].[tblPickingItem]
(
	[TransportID] ASC,
	[DeliveryNo] ASC
)
INCLUDE([StationID], [LocationGLABsID], [CargoItemID], [Qty]) ON [PRIMARY]
GO
